// Lets Swift call the vendored SpeexDSP echo canceller (see Sources/Echo.swift).
#include "speex/speex_echo.h"
#include "speex/speex_preprocess.h"
// Catches Objective-C exceptions for Swift (see Sources/Try.h).
#include "../../Sources/Try.h"
