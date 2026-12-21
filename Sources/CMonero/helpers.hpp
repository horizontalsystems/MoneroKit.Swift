// Copyright (C) MrCyjaneK and monero_c contributors
// https://github.com/MrCyjaneK/monero_c
//
// This library is free software: you can redistribute it and/or modify it
// under the terms of the GNU Lesser General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU Lesser General Public License for more details.
//
// You should have received a copy of the GNU Lesser General Public License
// along with this library. If not, see <https://www.gnu.org/licenses/>.
//
// Modified by Horizontal Systems (2026): exceptions are recorded instead of aborting the process,
// see MONERO_lastException().

#include <vector>
#include <string>
#include <set>
#include <sstream>
#include <cstdlib>
#include <exception>
#include <iostream>

// Debug macros
//
// An exception must not leave a C function and must not terminate the app, so it is recorded for
// the calling thread and the function returns its zero value. That value often looks valid
// (status 0 is OK, balance 0 is an empty wallet): callers must check MONERO_lastException()
// right after the call, on the same thread.
#define DEBUG_START()                                                             \
    monero_clearLastException();                                                  \
    try {

#define DEBUG_CATCH()                                                             \
    } catch (const std::exception &e) {                                           \
        monero_setLastException(e.what());                                        \
    } catch (...) {                                                               \
        monero_setLastException("Unknown exception");                             \
    }

#define DEBUG_END()                                                               \
    DEBUG_CATCH()                                                                 \
    return {};

#define DEBUG_END_VOID()                                                          \
    DEBUG_CATCH()

void monero_clearLastException() noexcept;
void monero_setLastException(const char* message) noexcept;
const char* monero_getLastException() noexcept;


const char* vectorToString(const std::vector<std::string>& vec, const std::string separator);
const char* vectorToString(const std::vector<uint32_t>& vec, const std::string separator);
const char* vectorToString(const std::vector<uint64_t>& vec, const std::string separator);
const char* vectorToString(const std::vector<std::set<uint32_t>>& vec, const std::string separator);
const char* vectorToString(const std::set<uint32_t>& intSet, const std::string separator);
std::set<std::string> splitString(const std::string& str, const std::string& delim);
std::vector<uint64_t> splitStringUint(const std::string& str, const std::string& delim);
std::vector<std::string> splitStringVector(const std::string& str, const std::string& delim);
