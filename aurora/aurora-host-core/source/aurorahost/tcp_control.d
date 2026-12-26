module aurorahost.tcp_control;

import aurorahost.control : ControlServer;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import core.time : msecs;
import core.thread : Thread;
import std.socket;
import std.string : indexOf;

/// Keep blocking socket I/O off the UI thread. A stalled observer must
/// neither stop the application nor accumulate an unbounded event backlog.
private final class Peer
{
    Socket socket;
    Thread writer;
    private Mutex _mutex;
    private Condition _ready;
    private string[] _pending;
    private size_t _bytes;
    private bool _closing;

    this(Socket client)
    {
        socket = client;
        socket.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, 1);
        socket.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, 500.msecs);
        _mutex = new Mutex();
        _ready = new Condition(_mutex);
        writer = new Thread(&sendLoop);
        writer.isDaemon = true;
        writer.start();
    }

    void post(string line)
    {
        synchronized (_mutex)
        {
            if (_closing)
                return;
            if (_bytes + line.length > 8 * 1024 * 1024 || _pending.length >= 4096)
            {
                _closing = true;
                _pending = null;
            }
            else
            {
                _pending ~= line;
                _bytes += line.length;
            }
            _ready.notify();
        }
    }

    void finish()
    {
        synchronized (_mutex)
        {
            _closing = true;
            _ready.notify();
        }
    }

    private void sendLoop()
    {
        scope (exit)
        {
            finish();
            socket.shutdown(SocketShutdown.BOTH);
            socket.close();
        }
        try
        {
            while (true)
            {
                string[] batch;
                synchronized (_mutex)
                {
                    while (!_closing && !_pending.length)
                        _ready.wait();
                    if (!_pending.length)
                        return;
                    batch = _pending;
                    _pending = null;
                    _bytes = 0;
                }
                foreach (line; batch)
                {
                    auto remaining = line ~ "\n";
                    while (remaining.length)
                    {
                        const sent = socket.send(remaining);
                        if (sent <= 0)
                            return;
                        remaining = remaining[cast(size_t) sent .. $];
                    }
                }
            }
        }
        catch (Exception) {} // the peer disconnected
    }
}

/// Loopback JSON lines. Events fan out, replies go only to the requester.
class TcpControl
{
    private ControlServer _server;
    private ushort _port;
    private TcpSocket _listener;
    private Thread _acceptThread;

    private Peer[] _clients;
    private Mutex _mutex;
    private bool _running;

    this(ControlServer server, ushort port)
    {
        _server = server;
        _port = port;
        _mutex = new Mutex();
    }

    void start()
    {
        _listener = new TcpSocket(AddressFamily.INET);
        _listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
        _listener.bind(new InternetAddress("127.0.0.1", _port));
        _listener.listen(16);
        _running = true;
        _server.mirror(delegate(string line) { broadcast(line); });
        _acceptThread = new Thread(delegate() { acceptLoop(); });
        _acceptThread.isDaemon = true;
        _acceptThread.start();
    }

    void stop()
    {
        _running = false;
        _server.mirror(null);
        if (_listener !is null)
            _listener.close();
        Peer[] clients;
        synchronized (_mutex)
        {
            clients = _clients;
            _clients = null;
        }
        foreach (client; clients)
            client.finish();
        foreach (client; clients)
            client.writer.join(false); // flush a final close response
    }

    ushort port() const
    {
        return _port;
    }

    private void acceptLoop()
    {
        while (_running)
        {
            Socket client;
            try
                client = _listener.accept();
            catch (Exception)
            {
                if (!_running)
                    break;
                continue;
            }
            try
            {
                synchronized (_mutex)
                {
                    if (!_running)
                    {
                        client.close();
                        break;
                    }
                    auto peer = new Peer(client);
                    _clients ~= peer;
                    startClient(peer);
                }
            }
            catch (Exception)
                client.close();
        }
    }

    private void startClient(Peer client)
    {
        auto worker = new Thread(delegate() { clientLoop(client); });
        worker.isDaemon = true;
        worker.start();
    }

    private void clientLoop(Peer client)
    {
        char[4096] buffer;
        char[] carry;
        try
        {
            while (_running)
            {
                const received = client.socket.receive(buffer);
                if (received <= 0)
                    break;
                carry ~= buffer[0 .. cast(size_t) received];
                if (carry.length > 8 * 1024 * 1024)
                    break;
                while (true)
                {
                    const newline = carry.indexOf('\n');
                    if (newline < 0)
                        break;
                    auto line = carry[0 .. newline];
                    carry = carry[newline + 1 .. $];
                    if (line.length > 0 && line[$ - 1] == '\r')
                        line = line[0 .. $ - 1];
                    if (line.length > 0)
                    {
                        _server.submit(line.idup, &client.post);
                    }
                }
            }
        }
        catch (Exception) {}
        removeClient(client);
    }

    private void removeClient(Peer client)
    {
        synchronized (_mutex)
        {
            foreach (index, current; _clients)
            {
                if (current is client)
                {
                    _clients = _clients[0 .. index] ~ _clients[index + 1 .. $];
                    break;
                }
            }
        }
        client.finish();
    }

    private void broadcast(string line)
    {
        synchronized (_mutex)
            foreach (client; _clients)
                client.post(line);
    }
}
