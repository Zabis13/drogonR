/**
 *
 *  @file WebSocketConnectionImpl.cc
 *  @author An Tao
 *
 *  Copyright 2018, An Tao.  All rights reserved.
 *  https://github.com/an-tao/drogon
 *  Use of this source code is governed by a MIT license
 *  that can be found in the License file.
 *
 *  Drogon
 *
 */

#include "WebSocketConnectionImpl.h"
#include "HttpAppFrameworkImpl.h"
#include <trantor/net/inner/WsCloseTrace.h>
#include <json/value.h>
#include <json/writer.h>
#include <thread>
// drogonR: throw instead of abort() — CRAN forbids abort in package .so.
#include <stdexcept>

using namespace drogon;

WebSocketConnectionImpl::WebSocketConnectionImpl(
    const trantor::TcpConnectionPtr &conn,
    bool isServer)
    : tcpConnectionPtr_(conn),
      localAddr_(conn->localAddr()),
      peerAddr_(conn->peerAddr()),
      isServer_(isServer),
      usingMask_(false)
{
}

WebSocketConnectionImpl::~WebSocketConnectionImpl()
{
    // A failed upgrade or a client disconnect can bypass server onClose().
    // Never start a handshake from the destructor.
    if (pingTimerId_ != trantor::InvalidTimerId)
        tcpConnectionPtr_->getLoop()->invalidateTimer(pingTimerId_);
}

void WebSocketConnectionImpl::send(const char *msg,
                                   uint64_t len,
                                   const WebSocketMessageType type)
{
    // drogonR patch: serialize data and close writes on the same loop.
    auto loop = tcpConnectionPtr_->getLoop();
    if (!loop->isInLoopThread())
    {
        loop->queueInLoop([self = shared_from_this(), type,
                           data = std::string(msg ? msg : "", len)] {
            self->send(data, type);
        });
        return;
    }
    if (closeState_ != CloseState::Open)
        return;
    unsigned char opcode;
    if (type == WebSocketMessageType::Text)
        opcode = 1;
    else if (type == WebSocketMessageType::Binary)
        opcode = 2;
    else if (type == WebSocketMessageType::Close)
    {
        closeInLoop(std::string(msg ? msg : "", len), false);
        return;
    }
    else if (type == WebSocketMessageType::Ping)
    {
        if (len > 125) return;
        opcode = 9;
    }
    else if (type == WebSocketMessageType::Pong)
    {
        if (len > 125) return;
        opcode = 10;
    }
    else
    {
        opcode = 0;
        assert(0);
    }
    sendWsData(msg, len, opcode);
}

void WebSocketConnectionImpl::sendWsData(const char *msg,
                                         uint64_t len,
                                         unsigned char opcode)
{
    LOG_TRACE << "send " << len << " bytes";

    // Format the frame
    std::string bytesFormatted;
    bytesFormatted.resize(len + 10);
    bytesFormatted[0] = char(0x80 | (opcode & 0x0f));

    int indexStartRawData = -1;

    if (len <= 125)
    {
        bytesFormatted[1] = static_cast<char>(len);
        indexStartRawData = 2;
    }
    else if (len <= 65535)
    {
        bytesFormatted[1] = 126;
        bytesFormatted[2] = ((len >> 8) & 255);
        bytesFormatted[3] = ((len) & 255);
        LOG_TRACE << "bytes[2]=" << (size_t)bytesFormatted[2];
        LOG_TRACE << "bytes[3]=" << (size_t)bytesFormatted[3];
        indexStartRawData = 4;
    }
    else
    {
        bytesFormatted[1] = 127;
        bytesFormatted[2] = ((len >> 56) & 255);
        bytesFormatted[3] = ((len >> 48) & 255);
        bytesFormatted[4] = ((len >> 40) & 255);
        bytesFormatted[5] = ((len >> 32) & 255);
        bytesFormatted[6] = ((len >> 24) & 255);
        bytesFormatted[7] = ((len >> 16) & 255);
        bytesFormatted[8] = ((len >> 8) & 255);
        bytesFormatted[9] = ((len) & 255);

        indexStartRawData = 10;
    }
    if (!isServer_)
    {
        int random;
        // Use the cached randomness if no one else is also using it. Otherwise
        // generate one from scratch.
        if (!usingMask_.exchange(true, std::memory_order_acq_rel))
        {
            if (masks_.empty())
            {
                masks_.resize(16);
                bool status =
                    utils::secureRandomBytes(masks_.data(),
                                             masks_.size() * sizeof(uint32_t));
                if (status == false)
                {
                    LOG_ERROR << "Failed to generate random numbers for "
                                 "WebSocket mask";
                    // drogonR: was abort().
                    throw std::runtime_error(
                        "drogon: secureRandomBytes() failed for WebSocket mask");
                }
            }
            random = masks_.back();
            masks_.pop_back();
            usingMask_.store(false, std::memory_order_release);
        }
        else
        {
            bool status = utils::secureRandomBytes(&random, sizeof(random));
            if (status == false)
            {
                LOG_ERROR
                    << "Failed to generate random numbers for WebSocket mask";
                // drogonR: was abort().
                throw std::runtime_error(
                    "drogon: secureRandomBytes() failed for WebSocket mask");
            }
        }

        bytesFormatted[1] = (bytesFormatted[1] | 0x80);
        bytesFormatted.resize(indexStartRawData + 4 + len);
        memcpy(&bytesFormatted[indexStartRawData], &random, sizeof(random));
        for (size_t i = 0; i < len; ++i)
        {
            bytesFormatted[indexStartRawData + 4 + i] =
                (msg[i] ^ bytesFormatted[indexStartRawData + (i % 4)]);
        }
    }
    else
    {
        bytesFormatted.resize(indexStartRawData);
        if (len) bytesFormatted.append(msg, len);
    }
    tcpConnectionPtr_->send(std::move(bytesFormatted));
}

void WebSocketConnectionImpl::send(const std::string_view msg,
                                   const WebSocketMessageType type)
{
    send(msg.data(), msg.length(), type);
}

void WebSocketConnectionImpl::sendJson(const Json::Value &json,
                                       const WebSocketMessageType type)
{
    static std::once_flag once;
    static Json::StreamWriterBuilder builder;
    std::call_once(once, []() {
        builder["commentStyle"] = "None";
        builder["indentation"] = "";
        if (!app().isUnicodeEscapingUsedInJson())
        {
            builder["emitUTF8"] = true;
        }
        auto &precision = app().getFloatPrecisionInJson();
        if (precision.first != 0)
        {
            builder["precision"] = precision.first;
            builder["precisionType"] = precision.second;
        }
    });
    auto msg = writeString(builder, json);
    send(msg.data(), msg.length(), type);
}

const trantor::InetAddress &WebSocketConnectionImpl::localAddr() const
{
    return localAddr_;
}

const trantor::InetAddress &WebSocketConnectionImpl::peerAddr() const
{
    return peerAddr_;
}

bool WebSocketConnectionImpl::connected() const
{
    return tcpConnectionPtr_->connected();
}

bool WebSocketConnectionImpl::disconnected() const
{
    return tcpConnectionPtr_->disconnected();
}

// drogonR patch: RFC 6455 sections 5.5 and 7. No negotiated extensions.
namespace
{
bool validWsCode(unsigned code)
{
    return (code >= 1000 && code <= 1014 && code != 1004 &&
            code != 1005 && code != 1006) ||
           (code >= 3000 && code <= 4999);
}

bool validWsUtf8(std::string_view text)
{
    size_t i = 0;
    while (i < text.size())
    {
        const auto first = static_cast<unsigned char>(text[i++]);
        if (first < 0x80) continue;
        if (first < 0xc2 || first > 0xf4) return false;
        const size_t count = first < 0xe0 ? 1 : first < 0xf0 ? 2 : 3;
        if (text.size() - i < count) return false;
        const auto second = static_cast<unsigned char>(text[i]);
        if ((first == 0xe0 && second < 0xa0) ||
            (first == 0xed && second > 0x9f) ||
            (first == 0xf0 && second < 0x90) ||
            (first == 0xf4 && second > 0x8f))
            return false;
        for (size_t j = 0; j < count; ++j)
            if ((text[i++] & 0xc0) != 0x80) return false;
    }
    return true;
}

std::string wsCodeBytes(unsigned code)
{
    const uint16_t net = htons(static_cast<uint16_t>(code));
    return std::string(reinterpret_cast<const char *>(&net), sizeof(net));
}
}  // namespace

void WebSocketConnectionImpl::shutdown(const CloseCode code,
                                       const std::string &reason)
{
    const unsigned value = static_cast<unsigned>(code);
    send(wsCodeBytes(validWsCode(value) ? value : 1002) + reason,
         WebSocketMessageType::Close);
}

void WebSocketConnectionImpl::closeInLoop(std::string payload,
                                           bool received, int error)
{
    if (closeState_ == CloseState::Closed ||
        closeState_ == CloseState::Exchanged || failed_)
        return;
    const bool sent = closeState_ == CloseState::Sent;
    if (sent && !received && !error) return;

    unsigned code = 0;
    if (payload.size() == 1 || payload.size() > 125)
        error = 1002;
    else if (!payload.empty())
    {
        code = (static_cast<unsigned char>(payload[0]) << 8) |
               static_cast<unsigned char>(payload[1]);
        if (!validWsCode(code)) error = 1002;
        else if (!validWsUtf8(std::string_view(payload).substr(2))) error = 1007;
    }
    if (error)
    {
        failed_ = true;
        closeCode_ = error;
        payload = wsCodeBytes(error);
    }
    else if (received)
    {
        closeCode_ = static_cast<int>(code);
        closeState_ = sent ? CloseState::Exchanged : CloseState::Received;
        // 1010 is client-only. Acknowledge it without a status code.
        if (isServer_ && code == 1010) payload.clear();
    }

    if (!sent)
    {
        disablePingInLoop();
        closeState_ = closeState_ == CloseState::Received
                          ? CloseState::Exchanged : CloseState::Sent;
        sendWsData(payload.data(), payload.size(), 8);
        closeTimer_ = tcpConnectionPtr_->getLoop()->runAfter(
            5.0, [weak = weak_from_this()] {
                if (auto self = weak.lock())
                {
                    self->closeTimer_ = trantor::InvalidTimerId;
                    if (self->closeState_ != CloseState::Closed)
                    {
                        trantor::traceWsClose("WS close timer fired");
                        self->failed_ = true;
                        self->forceClose();
                    }
                }
            });
    }
    // drogonR patch: keep reading after a local Close until the peer
    // replies. Once both frames are exchanged the server drains its writes
    // and closes locally. The timer still bounds a stalled write.
    if (isServer_ && closeState_ == CloseState::Exchanged)
    {
        trantor::traceWsClose("WS closing after flush");
        tcpConnectionPtr_->closeAfterFlush();
    }
    else if (received || failed_)
    {
        trantor::traceWsClose("WS requesting TCP shutdown");
        tcpConnectionPtr_->shutdown();
    }
}

void WebSocketConnectionImpl::onClose()
{
    if (closeState_ == CloseState::Closed) return;
    cleanClose_ = closeState_ == CloseState::Exchanged && !failed_ &&
                  (!isServer_ || tcpConnectionPtr_->writeShutdownSucceeded());
    closeState_ = CloseState::Closed;
    disablePingInLoop();
    if (closeTimer_ != trantor::InvalidTimerId)
    {
        tcpConnectionPtr_->getLoop()->invalidateTimer(closeTimer_);
        closeTimer_ = trantor::InvalidTimerId;
    }
    closeCallback_(shared_from_this());
}

void WebSocketConnectionImpl::forceClose()
{
    tcpConnectionPtr_->forceClose();
}

void WebSocketConnectionImpl::setPingMessage(
    const std::string &message,
    const std::chrono::duration<double> &interval)
{
    auto loop = tcpConnectionPtr_->getLoop();
    if (loop->isInLoopThread())
    {
        setPingMessageInLoop(std::string{message}, interval);
    }
    else
    {
        loop->queueInLoop(
            [msg = message, interval, thisPtr = shared_from_this()]() mutable {
                thisPtr->setPingMessageInLoop(std::move(msg), interval);
            });
    }
}

void WebSocketConnectionImpl::disablePing()
{
    auto loop = tcpConnectionPtr_->getLoop();
    if (loop->isInLoopThread())
    {
        disablePingInLoop();
    }
    else
    {
        loop->queueInLoop(
            [thisPtr = shared_from_this()]() { thisPtr->disablePingInLoop(); });
    }
}

// drogonR patch: assemble data fragments independently of control frames.
// Do not mutate the fragment state until the entire frame has arrived.
bool WebSocketMessageParser::parse(trantor::MsgBuffer *buffer, bool server)
{
    using Type = WebSocketMessageType;
    gotAll_ = false;
    while (buffer->readableBytes() >= 2)
    {
        const auto *p = reinterpret_cast<const unsigned char *>(buffer->peek());
        const auto available = buffer->readableBytes();
        const auto opcode = p[0] & 15;
        const bool fin = (p[0] & 0x80) != 0;
        const bool masked = (p[1] & 0x80) != 0;
        const bool control = opcode >= 8;
        const auto shortLen = p[1] & 127;
        if ((p[0] & 0x70) || masked != server ||
            (control && (!fin || shortLen > 125 || opcode > 10)) ||
            (!control && (opcode > 2 ||
             ((opcode == 0) != (fragmentType_ != Type::Unknown)))))
            return false;

        const size_t extended = shortLen == 126 ? 2 : shortLen == 127 ? 8 : 0;
        const size_t header = 2 + extended + (masked ? 4 : 0);
        if (available < header) return true;
        uint64_t length = extended ? 0 : shortLen;
        for (size_t i = 0; i < extended; ++i)
            length = (length << 8) | p[2 + i];
        if ((extended == 2 && length < 126) ||
            (extended == 8 && (length < 65536 || (p[2] & 0x80))))
            return false;

        std::string &dest = control ? message_ : fragments_;
        const size_t limit = server && !control
            ? HttpAppFrameworkImpl::instance().getClientMaxWebSocketMessageSize()
            : dest.max_size();
        if (dest.size() > limit || length > limit - dest.size())
        {
            errorCode_ = 1009;
            return false;
        }
        if (length > available - header) return true;
        const auto size = static_cast<size_t>(length);
        const auto offset = dest.size();
        dest.append(reinterpret_cast<const char *>(p + header), size);
        if (masked)
            for (size_t i = 0; i < size; ++i)
                dest[offset + i] ^= p[header - 4 + i % 4];
        buffer->retrieve(header + size);
        if (control)
        {
            type_ = opcode == 8 ? Type::Close : opcode == 9 ? Type::Ping : Type::Pong;
        }
        else
        {
            if (opcode != 0) fragmentType_ = opcode == 1 ? Type::Text : Type::Binary;
            if (!fin) continue;
            type_ = fragmentType_;
            fragmentType_ = Type::Unknown;
            message_.swap(fragments_);
            if (type_ == Type::Text && !validWsUtf8(message_))
            {
                errorCode_ = 1007;
                return false;
            }
        }
        gotAll_ = true;
        return true;
    }
    return true;
}

void WebSocketConnectionImpl::onNewMessage(
    const trantor::TcpConnectionPtr &, trantor::MsgBuffer *buffer)
{
    auto self = shared_from_this();
    while (buffer->readableBytes())
    {
        if (failed_ || closeState_ == CloseState::Exchanged ||
            closeState_ == CloseState::Closed)
        {
            buffer->retrieveAll();
            return;
        }
        if (!parser_.parse(buffer, isServer_))
        {
            buffer->retrieveAll();
            closeInLoop({}, false, parser_.errorCode());
            return;
        }
        std::string message;
        WebSocketMessageType type;
        if (!parser_.gotAll(message, type)) return;

        // One control-frame boundary for R and native routes.
        if (type == WebSocketMessageType::Close)
            closeInLoop(std::move(message), true);
        else if (type == WebSocketMessageType::Ping)
            sendWsData(message.data(), message.size(), 10);
        else if (closeState_ == CloseState::Open &&
                 (type == WebSocketMessageType::Text ||
                  type == WebSocketMessageType::Binary))
            messageCallback_(std::move(message), self, type);
    }
}

void WebSocketConnectionImpl::disablePingInLoop()
{
    if (pingTimerId_ != trantor::InvalidTimerId)
    {
        tcpConnectionPtr_->getLoop()->invalidateTimer(pingTimerId_);
        pingTimerId_ = trantor::InvalidTimerId;
    }
}

void WebSocketConnectionImpl::setPingMessageInLoop(
    std::string &&message,
    const std::chrono::duration<double> &interval)
{
    if (closeState_ != CloseState::Open) return;
    std::weak_ptr<WebSocketConnectionImpl> weakPtr = shared_from_this();
    disablePingInLoop();
    pingTimerId_ = tcpConnectionPtr_->getLoop()->runEvery(
        interval.count(), [weakPtr, message = std::move(message)]() {
            auto thisPtr = weakPtr.lock();
            if (thisPtr)
            {
                thisPtr->send(message, WebSocketMessageType::Ping);
            }
        });
}
