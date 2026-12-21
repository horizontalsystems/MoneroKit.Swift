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

#include "helpers.hpp"
#include <cstring>

// A fixed buffer rather than std::string: recording an exception must not allocate, because the
// exception may be std::bad_alloc.
static thread_local char last_exception[1024];
static thread_local bool has_last_exception = false;

// The message can contain seed words or file paths, so it is wiped, not only marked as read.
void zano_clearLastException() noexcept {
    if (has_last_exception) {
        memset(last_exception, 0, sizeof(last_exception));
        has_last_exception = false;
    }
}

void zano_setLastException(const char* message) noexcept {
    strncpy(last_exception, message != nullptr ? message : "", sizeof(last_exception) - 1);
    last_exception[sizeof(last_exception) - 1] = '\0';
    has_last_exception = true;
}

const char* zano_getLastException() noexcept {
    return has_last_exception ? last_exception : nullptr;
}

#ifdef __ANDROID__
#include <unistd.h>
#include <thread>
#include <android/log.h>

#define LOG_TAG "zanoc"
#define BUFFER_SIZE 1024*32

static int stdoutToLogcat(const char *buf, int size) {
    __android_log_write(ANDROID_LOG_INFO, LOG_TAG, buf);
    return size;
}

static int stderrToLogcat(const char *buf, int size) {
    __android_log_write(ANDROID_LOG_ERROR, LOG_TAG, buf);
    return size;
}

static void redirectStdoutThread(int pipe_stdout[2]) {
    char bufferStdout[BUFFER_SIZE];
    while (true) {
        int read_size = read(pipe_stdout[0], bufferStdout, sizeof(bufferStdout) - 1);
        if (read_size > 0) {
            bufferStdout[read_size] = '\0';
            stdoutToLogcat(bufferStdout, read_size);
        }
    }
}

static void redirectStderrThread(int pipe_stderr[2]) {
    char bufferStderr[BUFFER_SIZE];
    while (true) {
        int read_size = read(pipe_stderr[0], bufferStderr, sizeof(bufferStderr) - 1);
        if (read_size > 0) {
            bufferStderr[read_size] = '\0';
            stderrToLogcat(bufferStderr, read_size);
        }
    }
}

static void setupAndroidLogging() {
    static int pfdStdout[2];
    static int pfdStderr[2];

    pipe(pfdStdout);
    pipe(pfdStderr);

    dup2(pfdStdout[1], STDOUT_FILENO);
    dup2(pfdStderr[1], STDERR_FILENO);

    std::thread stdoutThread(redirectStdoutThread, pfdStdout);
    std::thread stderrThread(redirectStderrThread, pfdStderr);

    stdoutThread.detach();
    stderrThread.detach();
}

#endif // __ANDROID__

// Unique constructor name for Zano - prevents conflict with MoneroKit
__attribute__((constructor))
static void zano_library_init() {
#ifdef __ANDROID__
    setupAndroidLogging();
#endif
}
