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
// see ZANO_lastException().

#ifndef ZANO_HELPERS_HPP
#define ZANO_HELPERS_HPP

#include <cstdlib>
#include <exception>
#include <iostream>

// Debug macros for exception handling in C API functions
//
// An exception must not leave a C function and must not terminate the app, so it is recorded for
// the calling thread and the function returns its zero value. That value often looks valid
// (status 0 is OK, balance 0 is an empty wallet): callers must check ZANO_lastException()
// right after the call, on the same thread.
#define DEBUG_START()                                                             \
    zano_clearLastException();                                                    \
    try {

#define DEBUG_CATCH()                                                             \
    } catch (const std::exception &e) {                                           \
        zano_setLastException(e.what());                                          \
    } catch (...) {                                                               \
        zano_setLastException("Unknown exception");                               \
    }

#define DEBUG_END()                                                               \
    DEBUG_CATCH()                                                                 \
    return {};

#define DEBUG_END_VOID()                                                          \
    DEBUG_CATCH()

void zano_clearLastException() noexcept;
void zano_setLastException(const char* message) noexcept;
const char* zano_getLastException() noexcept;

// Note: Helper functions (vectorToString, splitString, etc.) were removed
// as they are not used by Zano's plain_wallet API and caused duplicate
// symbol conflicts when linking with MoneroKit.

#endif // ZANO_HELPERS_HPP
