/* -*- Mode: C++; tab-width: 4; c-basic-offset: 4; indent-tabs-mode: nil -*- */
/*
 *   Copyright 2026. Couchbase, Inc.
 *
 *   Licensed under the Apache License, Version 2.0 (the "License");
 *   you may not use this file except in compliance with the License.
 *   You may obtain a copy of the License at
 *
 *       http://www.apache.org/licenses/LICENSE-2.0
 *
 *   Unless required by applicable law or agreed to in writing, software
 *   distributed under the License is distributed on an "AS IS" BASIS,
 *   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 *   See the License for the specific language governing permissions and
 *   limitations under the License.
 */

#include "framework/errors.hxx"
#include "framework/test_registry.hxx"

#include "benchmark/fake_server.hxx"

#include "core/cluster.hxx"
#include "core/transactions.hxx"
#include "core/transactions/attempt_context_impl.hxx"
#include "core/transactions/attempt_context_testing_hooks.hxx"
#include "core/transactions/error_list.hxx"
#include "core/transactions/internal/transaction_context.hxx"
#include "core/utils/connection_string.hxx"

#include <couchbase/codec/codec_flags.hxx>
#include <couchbase/codec/encoded_value.hxx>
#include <couchbase/transactions/transaction_query_options.hxx>

#include <asio/io_context.hpp>

#include <array>
#include <atomic>
#include <cstddef>
#include <exception>
#include <future>
#include <memory>
#include <optional>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace couchbase::test
{
namespace
{
namespace transactions = couchbase::core::transactions;

struct fake_txn_fixture {
  bench::fake_server server{};
  asio::io_context io{};
  asio::executor_work_guard<asio::io_context::executor_type> work{ asio::make_work_guard(io) };
  std::thread io_thread{};
  couchbase::core::cluster cluster{ io };
  std::shared_ptr<transactions::transactions> txns{};

  explicit fake_txn_fixture(
    std::unique_ptr<transactions::attempt_context_testing_hooks> hooks = nullptr)
    : io_thread([this]() {
      io.run();
    })
  {
    auto origin = couchbase::core::origin(
      couchbase::core::cluster_credentials{ server.username(), server.password() },
      couchbase::core::utils::parse_connection_string(server.connection_string()));
    {
      std::promise<std::error_code> p;
      cluster.open(origin, [&p](std::error_code ec) {
        p.set_value(ec);
      });
      assert_success(p.get_future().get(), "open cluster against fake_server");
    }
    {
      std::promise<std::error_code> p;
      cluster.open_bucket("default", [&p](std::error_code ec) {
        p.set_value(ec);
      });
      assert_success(p.get_future().get(), "open default bucket");
    }

    couchbase::transactions::transactions_config cfg{};
    cfg.cleanup_config().cleanup_lost_attempts(false);
    cfg.cleanup_config().cleanup_client_attempts(false);
    auto built = cfg.build();
    if (hooks) {
      built.attempt_context_hooks =
        std::shared_ptr<transactions::attempt_context_testing_hooks>(std::move(hooks));
    }
    auto [ec, created] = transactions::transactions::create(cluster, built).get();
    assert_success(ec, "create core transactions instance");
    txns = std::move(created);
  }

  ~fake_txn_fixture()
  {
    if (txns) {
      txns->close();
    }
    std::promise<void> p;
    cluster.close([&p]() {
      p.set_value();
    });
    p.get_future().get();
    work.reset();
    if (io_thread.joinable()) {
      io_thread.join();
    }
  }

  auto new_attempt() -> std::pair<std::shared_ptr<transactions::transaction_context>,
                                  std::shared_ptr<transactions::attempt_context_impl>>
  {
    auto tctx = transactions::transaction_context::create(*txns);
    tctx->add_attempt();
    auto actx = transactions::attempt_context_impl::create(tctx);
    return { std::move(tctx), std::move(actx) };
  }
};

struct copy_counter {
  std::atomic<std::size_t> copies{ 0 };
  std::atomic<std::size_t> moves{ 0 };
  std::atomic<std::size_t> calls{ 0 };
};

template<std::size_t PadBytes>
struct counted_get_handler {
  copy_counter* counter;
  std::promise<std::exception_ptr>* done;
  std::array<std::byte, PadBytes> pad{};

  counted_get_handler(copy_counter* c, std::promise<std::exception_ptr>* p) noexcept
    : counter(c)
    , done(p)
  {
  }

  counted_get_handler(const counted_get_handler& other) noexcept
    : counter(other.counter)
    , done(other.done)
    , pad(other.pad)
  {
    counter->copies.fetch_add(1, std::memory_order_relaxed);
  }

  counted_get_handler(counted_get_handler&& other) noexcept
    : counter(other.counter)
    , done(other.done)
    , pad(other.pad)
  {
    counter->moves.fetch_add(1, std::memory_order_relaxed);
  }

  auto operator=(const counted_get_handler& other) noexcept -> counted_get_handler&
  {
    counter = other.counter;
    done = other.done;
    pad = other.pad;
    counter->copies.fetch_add(1, std::memory_order_relaxed);
    return *this;
  }

  auto operator=(counted_get_handler&& other) noexcept -> counted_get_handler&
  {
    counter = other.counter;
    done = other.done;
    pad = other.pad;
    counter->moves.fetch_add(1, std::memory_order_relaxed);
    return *this;
  }

  ~counted_get_handler() = default;

  void operator()(std::exception_ptr err,
                  std::optional<transactions::transaction_get_result> /*res*/) const
  {
    counter->calls.fetch_add(1, std::memory_order_relaxed);
    done->set_value(std::move(err));
  }
};

auto
extract_txn_error(const std::exception_ptr& err)
  -> std::optional<transactions::transaction_operation_failed>
{
  if (!err) {
    return std::nullopt;
  }
  try {
    std::rethrow_exception(err);
  } catch (const transactions::transaction_operation_failed& e) {
    return e;
  } catch (...) {
    return std::nullopt;
  }
}

void
error_list_merge_error_returns_nullopt_when_empty([[maybe_unused]] context& ctx)
{
  transactions::error_list errors;
  assert_true(errors.empty(), "new error_list is empty");
  assert_false(errors.merge_error().has_value(), "merge_error returns nullopt on empty list");
  assert_false(errors.merge_error(transactions::PREVIOUS_OPERATION_FAILED).has_value(),
               "merge_error with cause returns nullopt on empty list");
}

void
error_list_merge_error_preserves_precedence_and_cause_without_throwing(
  [[maybe_unused]] context& ctx)
{
  transactions::error_list errors;
  errors.push_back(
    transactions::transaction_operation_failed(transactions::FAIL_TRANSIENT, "transient failure")
      .retry());
  errors.push_back(
    transactions::transaction_operation_failed(transactions::FAIL_OTHER, "fatal failure")
      .no_rollback());

  auto merged = errors.merge_error(transactions::PREVIOUS_OPERATION_FAILED);
  assert_true(merged.has_value(), "merge_error returns composite error without throwing");
  assert_eq(merged->cause(),
            transactions::PREVIOUS_OPERATION_FAILED,
            "requested cause overrides merged error cause");
  assert_false(merged->should_retry(), "no_rollback error clears retry");
  assert_false(merged->should_rollback(), "no_rollback takes precedence over retryable error");
}

void
move_only_handlers_accepted_by_all_core_async_operations([[maybe_unused]] context& ctx)
{
  fake_txn_fixture fix;
  const couchbase::core::document_id id{ "default", "_default", "_default", "missing-move-only" };
  const transactions::transaction_get_result dummy_doc{
    id, couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
    1,  {},
    {},
  };

  // Exercise real KV get_optional and get against fake_server with move-only handlers.
  {
    auto [tctx, actx] = fix.new_attempt();
    std::shared_ptr<transactions::async_attempt_context> async_ctx = actx;
    {
      auto token = std::make_unique<int>(101);
      std::promise<int> p;
      async_ctx->get_optional(
        id,
        [tok = std::move(token), &p](std::exception_ptr err,
                                     std::optional<transactions::transaction_get_result> res) {
          assert_false(static_cast<bool>(err), "get_optional on missing doc succeeds");
          assert_false(res.has_value(), "missing doc yields empty optional");
          p.set_value(*tok);
        });
      assert_eq(p.get_future().get(), 101, "move-only get_optional callback runs");
    }

    // Commit with a move-only handler, then verify every core async entry point accepts a
    // move-only handler through begin_op() rejection without copying.
    {
      auto token = std::make_unique<int>(202);
      std::promise<int> p;
      async_ctx->commit([tok = std::move(token), &p](std::exception_ptr err) {
        assert_false(static_cast<bool>(err), "empty commit succeeds");
        p.set_value(*tok);
      });
      assert_eq(p.get_future().get(), 202, "move-only commit callback runs");
    }

    auto expect_move_only_reject = [](auto&& invoke, int expected) {
      auto token = std::make_unique<int>(expected);
      std::promise<int> p;
      invoke([tok = std::move(token), &p](std::exception_ptr err, auto&&...) {
        assert_true(static_cast<bool>(err), "post-commit op reports conflict error");
        p.set_value(*tok);
      });
      assert_eq(p.get_future().get(), expected, "move-only callback ran with owned token");
    };

    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->get(id, std::move(h));
      },
      1);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->get_optional(id, std::move(h));
      },
      2);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->get_replica_from_preferred_server_group(id, std::move(h));
      },
      3);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->get_multi(
          { id }, transactions::transaction_get_multi_mode::prioritise_latency, std::move(h));
      },
      4);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->get_multi_replicas_from_preferred_server_group(
          { id },
          transactions::transaction_get_multi_replicas_from_preferred_server_group_mode::
            prioritise_latency,
          std::move(h));
      },
      5);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->insert(
          id,
          couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
          std::move(h));
      },
      6);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->replace(
          dummy_doc,
          couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
          std::move(h));
      },
      7);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->remove(dummy_doc, std::move(h));
      },
      8);
    expect_move_only_reject(
      [&](auto&& h) {
        async_ctx->query("SELECT 1", {}, std::nullopt, std::move(h));
      },
      9);
  }

  // Exercise rollback with a move-only handler as well.
  {
    auto [tctx, actx] = fix.new_attempt();
    std::shared_ptr<transactions::async_attempt_context> async_ctx = actx;
    auto token = std::make_unique<int>(303);
    std::promise<int> p;
    async_ctx->rollback([tok = std::move(token), &p](std::exception_ptr err) {
      assert_false(static_cast<bool>(err), "empty rollback succeeds");
      p.set_value(*tok);
    });
    assert_eq(p.get_future().get(), 303, "move-only rollback callback runs");
  }
}

void
callbacks_are_never_copied_across_prologue_and_kv_paths([[maybe_unused]] context& ctx)
{
  fake_txn_fixture fix;
  const couchbase::core::document_id id{ "default", "_default", "_default", "missing-zero-copy" };

  // 48-byte handler exercises inline movable_function storage without copying.
  static_assert(sizeof(counted_get_handler<32>) == 48);

  // 1. Normal KV get_optional round-trip.
  {
    auto [tctx, actx] = fix.new_attempt();
    copy_counter counter;
    std::promise<std::exception_ptr> p;
    actx->get_optional(id, counted_get_handler<32>{ &counter, &p });
    auto err = p.get_future().get();
    assert_false(static_cast<bool>(err), "get_optional completes without error");
    assert_eq(counter.calls.load(), std::size_t{ 1 }, "callback invoked once");
    assert_eq(counter.copies.load(), std::size_t{ 0 }, "get_optional never copies callback");
  }

  // 2. Normal KV get missing-doc error + subsequent existing-error prologue rejection.
  {
    auto [tctx, actx] = fix.new_attempt();
    {
      copy_counter counter;
      std::promise<std::exception_ptr> p;
      actx->get(id, counted_get_handler<32>{ &counter, &p });
      auto err = extract_txn_error(p.get_future().get());
      assert_true(err.has_value(), "missing get reports transaction_operation_failed");
      assert_eq(
        err->ec(), transactions::FAIL_DOC_NOT_FOUND, "missing get reports FAIL_DOC_NOT_FOUND");
      assert_eq(counter.copies.load(), std::size_t{ 0 }, "failed get never copies callback");
    }
    {
      copy_counter counter;
      std::promise<std::exception_ptr> p;
      actx->get_optional(id, counted_get_handler<32>{ &counter, &p });
      auto err = extract_txn_error(p.get_future().get());
      assert_true(err.has_value(),
                  "subsequent op after error reports transaction_operation_failed");
      assert_eq(err->cause(),
                transactions::PREVIOUS_OPERATION_FAILED,
                "begin_op reports PREVIOUS_OPERATION_FAILED");
      assert_eq(
        counter.copies.load(), std::size_t{ 0 }, "existing-error reject never copies callback");
    }
  }

  // 3. Post-rollback prologue rejection across all begin_op() state mappings.
  {
    auto attempt = fix.new_attempt();
    auto& actx = attempt.second;
    {
      std::promise<std::exception_ptr> p;
      actx->rollback([&p](std::exception_ptr err) {
        p.set_value(std::move(err));
      });
      assert_false(static_cast<bool>(p.get_future().get()), "rollback succeeds");
    }
    auto check_reject = [&actx, &id](transactions::attempt_state state,
                                     transactions::external_exception expected_cause,
                                     const char* label) {
      actx->state(state);
      copy_counter counter;
      std::promise<std::exception_ptr> p;
      actx->get(id, counted_get_handler<32>{ &counter, &p });
      auto err = extract_txn_error(p.get_future().get());
      assert_true(err.has_value(), std::string(label) + ": reports transaction_operation_failed");
      assert_eq(err->cause(), expected_cause, std::string(label) + ": reports expected cause");
      assert_eq(counter.copies.load(), std::size_t{ 0 }, std::string(label) + ": never copies cb");
    };
    check_reject(transactions::attempt_state::NOT_STARTED,
                 transactions::CONCURRENT_OPERATIONS_DETECTED_ON_SAME_DOCUMENT,
                 "pending/empty-rollback state");
    check_reject(transactions::attempt_state::ROLLED_BACK,
                 transactions::TRANSACTION_ALREADY_ABORTED,
                 "rolled-back state");
    check_reject(transactions::attempt_state::COMMITTED,
                 transactions::TRANSACTION_ALREADY_COMMITTED,
                 "committed state");
  }
}

void
throwing_expiry_hook_in_do_get_and_replace_completes_callback([[maybe_unused]] context& ctx)
{
  enum class mode {
    none,
    throw_runtime_in_get,
    throw_client_expiry_in_replace,
    throw_runtime_in_replace,
  };
  auto active_mode = std::make_shared<std::atomic<mode>>(mode::none);

  auto hooks = std::make_unique<transactions::attempt_context_testing_hooks>();
  hooks->has_expired_client_side = [active_mode](std::shared_ptr<transactions::attempt_context>,
                                                 const std::string& stage,
                                                 std::optional<const std::string>) -> bool {
    const auto m = active_mode->load(std::memory_order_acquire);
    if (m == mode::throw_runtime_in_get && stage == transactions::STAGE_GET) {
      throw std::runtime_error("injected do_get failure");
    }
    if (m == mode::throw_client_expiry_in_replace && stage == transactions::STAGE_REPLACE) {
      throw transactions::client_error(transactions::FAIL_EXPIRY,
                                       "injected replace expiry client_error");
    }
    if (m == mode::throw_runtime_in_replace && stage == transactions::STAGE_REPLACE) {
      throw std::runtime_error("injected replace runtime error");
    }
    return false;
  };

  fake_txn_fixture fix(std::move(hooks));
  const couchbase::core::document_id id{ "default", "_default", "_default", "hook-fault-doc" };
  const transactions::transaction_get_result doc{
    id, couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
    42, {},
    {},
  };

  // 1. Throw inside do_get() completes move-only callback with FAIL_OTHER instead of escaping.
  {
    active_mode->store(mode::throw_runtime_in_get, std::memory_order_release);
    auto [tctx, actx] = fix.new_attempt();
    auto token = std::make_unique<int>(11);
    std::promise<std::pair<int, std::exception_ptr>> p;
    actx->get(id,
              [tok = std::move(token), &p](std::exception_ptr err,
                                           std::optional<transactions::transaction_get_result>) {
                p.set_value({ *tok, std::move(err) });
              });
    auto [got_tok, err_ptr] = p.get_future().get();
    assert_eq(got_tok, 11, "move-only callback ran for do_get throw");
    auto err = extract_txn_error(err_ptr);
    assert_true(err.has_value(), "do_get throw yields transaction_operation_failed");
    assert_eq(err->ec(), transactions::FAIL_OTHER, "do_get throw reports FAIL_OTHER");
  }

  // 2. client_error(FAIL_EXPIRY) inside replace() completes callback with EXPIRED instead of
  // throwing out of ensure_open_bucket().
  {
    active_mode->store(mode::throw_client_expiry_in_replace, std::memory_order_release);
    auto [tctx, actx] = fix.new_attempt();
    std::shared_ptr<transactions::async_attempt_context> async_ctx = actx;
    auto token = std::make_unique<int>(22);
    std::promise<std::pair<int, std::exception_ptr>> p;
    async_ctx->replace(
      doc,
      couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
      [tok = std::move(token), &p](std::exception_ptr err,
                                   std::optional<transactions::transaction_get_result>) {
        p.set_value({ *tok, std::move(err) });
      });
    auto [got_tok, err_ptr] = p.get_future().get();
    assert_eq(got_tok, 22, "move-only callback ran for replace client_error");
    auto err = extract_txn_error(err_ptr);
    assert_true(err.has_value(), "replace client_error yields transaction_operation_failed");
    assert_eq(err->ec(), transactions::FAIL_EXPIRY, "replace client_error preserves FAIL_EXPIRY");
    assert_eq(err->to_raise(), transactions::EXPIRED, "replace client_error marks EXPIRED");
  }

  // 3. Generic std::runtime_error inside replace() completes callback with FAIL_OTHER instead of
  // escaping ensure_open_bucket().
  {
    active_mode->store(mode::throw_runtime_in_replace, std::memory_order_release);
    auto [tctx, actx] = fix.new_attempt();
    std::shared_ptr<transactions::async_attempt_context> async_ctx = actx;
    auto token = std::make_unique<int>(33);
    std::promise<std::pair<int, std::exception_ptr>> p;
    async_ctx->replace(
      doc,
      couchbase::codec::encoded_value{ {}, couchbase::codec::codec_flags::json_common_flags },
      [tok = std::move(token), &p](std::exception_ptr err,
                                   std::optional<transactions::transaction_get_result>) {
        p.set_value({ *tok, std::move(err) });
      });
    auto [got_tok, err_ptr] = p.get_future().get();
    assert_eq(got_tok, 33, "move-only callback ran for replace std::exception");
    auto err = extract_txn_error(err_ptr);
    assert_true(err.has_value(), "replace runtime_error yields transaction_operation_failed");
    assert_eq(err->ec(), transactions::FAIL_OTHER, "replace runtime_error reports FAIL_OTHER");
  }
}

void
query_without_service_completes_move_only_callback_via_single_waiter([[maybe_unused]] context& ctx)
{
  fake_txn_fixture fix;
  auto [tctx, actx] = fix.new_attempt();
  std::shared_ptr<transactions::async_attempt_context> async_ctx = actx;

  auto token = std::make_unique<int>(77);
  std::promise<std::pair<int, std::exception_ptr>> p;
  async_ctx->query(
    "SELECT 1",
    {},
    std::nullopt,
    [tok = std::move(token), &p](std::exception_ptr err,
                                 std::optional<couchbase::core::operations::query_response>) {
      p.set_value({ *tok, std::move(err) });
    });
  auto [got_tok, err_ptr] = p.get_future().get();
  assert_eq(got_tok, 77, "move-only query callback ran");
  auto err = extract_txn_error(err_ptr);
  assert_true(err.has_value(), "query without query service yields transaction_operation_failed");
  assert_eq(err->cause(),
            transactions::SERVICE_NOT_AVAILABLE_EXCEPTION,
            "query reports SERVICE_NOT_AVAILABLE_EXCEPTION");
}
} // namespace

auto
tests() -> test_suite
{
  return {
    suite_name,
    {
      { CASE(error_list_merge_error_returns_nullopt_when_empty) },
      { CASE(error_list_merge_error_preserves_precedence_and_cause_without_throwing) },
      { CASE(move_only_handlers_accepted_by_all_core_async_operations) },
      { CASE(callbacks_are_never_copied_across_prologue_and_kv_paths) },
      { CASE(throwing_expiry_hook_in_do_get_and_replace_completes_callback) },
      { CASE(query_without_service_completes_move_only_callback_via_single_waiter) },
    },
  };
}

} // namespace couchbase::test
