#pragma once

// drogonR patch: the disconnect test sets this path in its child Rscript.
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <fstream>

namespace trantor
{
inline void traceWsClose(const char *event, int fd = -1, int error = 0)
{
    const int savedErrno = errno;
    const char *path = std::getenv("DROGONR_TEST_WS_CLOSE_TRACE");
    if (path && *path)
    {
        using Clock = std::chrono::steady_clock;
        static const auto start = Clock::now();
        const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            Clock::now() - start);
        std::ofstream out(path, std::ios::app);
        out << '+' << ms.count() << "ms " << event;
        if (fd >= 0)
            out << " fd=" << fd;
        if (error)
            out << " errno=" << error;
        out << '\n';
    }
    errno = savedErrno;
}
}
