/* -*- Mode: C++; tab-width: 4; c-basic-offset: 4; indent-tabs-mode: nil -*- */
/*
 *   Copyright 2020-Present Couchbase, Inc.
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

#include <couchbase/export.hxx>

#include <cinttypes>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace couchbase
{
#ifndef COUCHBASE_CXX_CLIENT_DOXYGEN
class internal_search_row_location;
#endif

/**
 * @since 1.0.0
 * @committed
 */
class search_row_location
{
public:
  /**
   * @since 1.0.0
   * @internal
   */
  COUCHBASE_CXX_EXPORT explicit search_row_location(internal_search_row_location internal);

  COUCHBASE_CXX_EXPORT search_row_location();

  COUCHBASE_CXX_EXPORT ~search_row_location();

  search_row_location(const search_row_location&) = delete;
  search_row_location& operator=(const search_row_location&) = delete;

  COUCHBASE_CXX_EXPORT search_row_location(search_row_location&&) noexcept;
  COUCHBASE_CXX_EXPORT search_row_location& operator=(search_row_location&&) noexcept;

  [[nodiscard]] COUCHBASE_CXX_EXPORT auto field() const -> const std::string&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto term() const -> const std::string&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto position() const -> const std::uint64_t&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto start_offset() const -> const std::uint64_t&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto end_offset() const -> const std::uint64_t&;
  [[nodiscard]] COUCHBASE_CXX_EXPORT auto array_positions() const
    -> const std::optional<std::vector<std::uint64_t>>&;

private:
  std::unique_ptr<internal_search_row_location> internal_;
};

} // namespace couchbase
