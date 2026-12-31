#include <couchbase/best_effort_retry_strategy.hxx>
#include <couchbase/cluster.hxx>
#include <couchbase/codec/raw_string_transcoder.hxx>
#include <couchbase/codec/tao_json_serializer.hxx>
#include <couchbase/error_codes.hxx>
#include <couchbase/fail_fast_retry_strategy.hxx>
#include <couchbase/mutation_token.hxx>
#include <couchbase/upsert_options.hxx>

#include <chrono>
#include <iostream>
#include <memory>
#include <string>

struct custom_retry_strategy final : public couchbase::retry_strategy {
  auto retry_after(const couchbase::retry_request& /* req */, couchbase::retry_reason /* reason */)
    -> couchbase::retry_action override
  {
    return couchbase::retry_action::do_not_retry();
  }

  [[nodiscard]] auto to_string() const -> std::string override
  {
    return "custom_retry_strategy";
  }
};

int
main()
{
  auto ec = couchbase::errc::make_error_code(couchbase::errc::common::invalid_argument);
  if (!ec || ec.message().empty()) {
    return 1;
  }

  couchbase::upsert_options opts{};
  opts.expiry(std::chrono::seconds{ 30 });
  opts.expiry(std::chrono::system_clock::now() + std::chrono::seconds{ 60 });

  auto json_bytes =
    couchbase::codec::tao_json_serializer::serialize(tao::json::value{ { "hello", "conan2" } });
  auto decoded = couchbase::codec::tao_json_serializer::deserialize<tao::json::value>(json_bytes);
  if (decoded.at("hello").get_string() != "conan2") {
    return 2;
  }
  auto raw_encoded = couchbase::codec::raw_string_transcoder::encode(std::string{ "abc" });
  if (raw_encoded.data.size() != 3) {
    return 3;
  }

  auto best_effort = couchbase::make_best_effort_retry_strategy();
  couchbase::retry_strategy* base_ptr = best_effort.get();
  if (dynamic_cast<couchbase::best_effort_retry_strategy*>(base_ptr) == nullptr) {
    return 4;
  }
  auto fail_fast = couchbase::make_fail_fast_retry_strategy();
  auto custom = std::make_shared<custom_retry_strategy>();

  couchbase::cluster_options cluster_opts{ "Administrator", "password" };
  cluster_opts.default_retry_strategy(custom);
  couchbase::cluster c{};
  (void)c;
  (void)fail_fast;

  std::cout << "CONSUMER_SMOKE_OK\n";
  return 0;
}
