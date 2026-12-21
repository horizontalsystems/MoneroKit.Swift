import CMonero

/// Runs one bridge call and throws if it raised a native exception.
///
/// On an exception the bridge returns a zero value that can look valid (status 0 is OK, balance 0
/// is an empty wallet), so the results of bridge calls must not be used without this check. The
/// exception belongs to the last bridge call on the current thread, hence one call per closure.
func nativeCall<T>(_ body: () -> T) throws -> T {
    let result = body()

    // The message is not used: it can contain seed words, file paths (which contain the
    // password) and node addresses, and the error reaches logs and the UI.
    if MONERO_lastException() != nil {
        MONERO_clearLastException()
        throw MoneroCoreError.nativeException("The wallet library reported an error")
    }

    return result
}

/// Same as `nativeCall`, for calls that return a string: copies and frees it.
func nativeString(_ body: () -> UnsafePointer<CChar>?) throws -> String? {
    try stringFromCString(nativeCall(body))
}
