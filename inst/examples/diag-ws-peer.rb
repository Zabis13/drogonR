# Local test peer for diag-ws-close.R. Ruby standard library only.
require 'socket'
require 'securerandom'
require 'base64'
require 'digest/sha1'
require 'timeout'

OP = { 0 => 'Continuation', 1 => 'Text', 2 => 'Binary', 8 => 'Close',
       9 => 'Ping', 10 => 'Pong' }.freeze
PORT, TRIAL = ARGV.take(2).map { |x| Integer(x) }
MODE = ARGV.fetch(2)
STDOUT.sync = true

def note(event)
  puts format('%.6f peer trial=%d port=%d %s', Time.now.to_f, TRIAL, PORT, event)
end

def frame(direction, op, bytes)
  note("#{direction} opcode=#{op} #{OP[op]} hex=#{bytes.unpack1('H*').upcase}")
end

def send_frame(s, op, bytes)
  mask = SecureRandom.random_bytes(4)
  data = bytes.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }
  frame('send', op, bytes)
  s.write([0x80 | op, 0x80 | bytes.bytesize].pack('C*') + mask + data.pack('C*'))
end

def receive(s)
  hdr = s.read(2)
  return nil unless hdr
  raise 'Short frame header' unless hdr.bytesize == 2
  first, len = hdr.unpack('C2')
  raise 'Expected an unmasked, short server frame' if len > 125
  payload = s.read(len)
  raise 'Truncated frame' unless payload && payload.bytesize == len
  op = first & 15
  frame('receive', op, payload)
  [op, payload]
end

Timeout.timeout(8) do
  s = TCPSocket.new('127.0.0.1', PORT)
  begin
    note("ruby=#{RUBY_VERSION} local_port=#{s.addr[1]} mode=#{MODE}")
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    s.write(["GET /ws HTTP/1.1", "Host: 127.0.0.1:#{PORT}", "Upgrade: websocket",
             "Connection: Upgrade", "Sec-WebSocket-Key: #{key}",
             "Sec-WebSocket-Version: 13", "", ""].join("\r\n"))
    headers = s.gets("\r\n\r\n", 16384)
    accept = Base64.strict_encode64(Digest::SHA1.digest(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'))
    unless headers && headers.start_with?('HTTP/1.1 101 ') &&
           headers[/^Sec-WebSocket-Accept:\s*(\S+)/i, 1] == accept
      raise 'WebSocket upgrade failed'
    end
    send_frame(s, 1, 'hi')
    raise 'Echo mismatch' unless receive(s) == [1, 'hi']
    if MODE == 'frames'
      send_frame(s, 2, 'bin')
      receive(s)
      send_frame(s, 9, 'ping')
      send_frame(s, 10, 'pong')
      while IO.select([s], nil, nil, 0.15)
        break unless receive(s)
      end
    end
    if MODE == 'rst'
      s.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii'))
      note('disconnect SO_LINGER=0 no_close_frame')
      s.close
      note('reply_close=NA code=NA outcome=abortive_close')
    else
      note('disconnect Close=1000')
      send_frame(s, 8, [1000].pack('n'))
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      reply = false
      code = 'NA'
      outcome = 'timeout'
      begin
        loop do
          left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          break if left <= 0 || !IO.select([s], nil, nil, left)
          packet = receive(s)
          unless packet
            outcome = 'EOF'
            break
          end
          next unless packet.first == 8
          reply = true
          code = packet.last.unpack1('n') if packet.last.bytesize >= 2
          outcome = 'Close'
          break
        end
      rescue Errno::ECONNRESET
        outcome = 'ECONNRESET'
      end
      note("reply_close=#{reply} code=#{code} outcome=#{outcome}")
    end
  ensure
    s.close unless s.closed?
  end
end
