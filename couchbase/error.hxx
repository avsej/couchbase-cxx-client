/* -*- Mode: C++; tab-width: 4; c-basic-offset: 4; indent-tabs-mode: nil -*- */
/*
 *   Copyright 2024. Couchbase, Inc.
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

#pragma once

#include <couchbase/error_context.hxx>
#include <couchbase/export.hxx>
#include <couchbase/node_id.hxx>

#include <memory>
#include <optional>
#include <string>
#include <system_error>

namespace couchbase
{
class error
{
public:
  error() = default;
  COUCHBASE_CXX_EXPORT error(std::error_code ec, std::string message = {}, error_context ctx = {});

  /**
   * Constructs an error that wraps another error as its underlying cause.
   *
   * @since 1.0.0
   * @committed
   */
  COUCHBASE_CXX_EXPORT error(std::error_code ec,
                             std::string message,
                             error_context ctx,
                             error cause);

  /**
   * Constructs an error carrying the identity of the cluster node that
   * returned it. Used by the KV path to attach the @c node_id from the
   * session that handled the request.
   *
   * @since 1.3.2
   * @uncommitted
   */
  COUCHBASE_CXX_EXPORT error(std::error_code ec,
                             std::string message,
                             error_context ctx,
                             couchbase::node_id node_id);

  /**
   * Constructs an error that both wraps an underlying cause and carries the
   * identity of the cluster node where the failure originated. Used when a
   * higher-level path (e.g. transactions) wraps a KV failure — without this
   * overload the outer error would silently lose @c node_id() attribution
   * even though the inner @c cause()->node_id() is populated.
   *
   * @since 1.3.2
   * @uncommitted
   */
  COUCHBASE_CXX_EXPORT error(std::error_code ec,
                             std::string message,
                             error_context ctx,
                             error cause,
                             couchbase::node_id node_id);

  [[nodiscard]] COUCHBASE_CXX_EXPORT auto ec() const -> std::error_code;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto message() const -> const std::string&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto ctx() const -> const error_context&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto cause() const -> std::optional<error>;

  /**
   * Returns the identity of the cluster node where the error occurred.
   *
   * The returned node_id is default-constructed (falsy) when the node
   * could not be determined (e.g. for non-KV errors).
   *
   * @return identity of the node that returned the error
   *
   * @since 1.3.2
   * @uncommitted
   */
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto node_id() const -> const couchbase::node_id&;

  COUCHBASE_CXX_EXPORT explicit operator bool() const;
  COUCHBASE_CXX_EXPORT auto operator==(const error& other) const -> bool;

private:
  std::error_code ec_{};
  std::string message_{};
  error_context ctx_{};
  std::shared_ptr<error> cause_{};
  couchbase::node_id node_id_{};
};

} // namespace couchbase
