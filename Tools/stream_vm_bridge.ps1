# In the throwaway VM: a TCP connection carrying datagrams, each with its length in front, to and from
# UDP on this computer. QEMU's isolated network forwards TCP both ways, but not UDP replies, so this
# is the last step of the app's way to the streamer (see stream_vm.mjs). Dot-source, then
# [Bridge]::Start(listenPort, udpPort).
Add-Type -TypeDefinition @'
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Threading;

public static class Bridge {
    public static void Start(int listen, int udp) {
        TcpListener door = new TcpListener(IPAddress.Any, listen);
        door.Start();
        Thread t = new Thread(() => {
            while (true) {
                TcpClient c = door.AcceptTcpClient();
                c.NoDelay = true;
                UdpClient u = new UdpClient();
                u.Connect(IPAddress.Loopback, udp);
                NetworkStream s = c.GetStream();
                Thread back = new Thread(() => {
                    while (c.Connected) {
                        byte[] d;
                        // "Nothing is listening there yet" arrives as an error, and passes.
                        try { IPEndPoint from = null; d = u.Receive(ref from); }
                        catch (SocketException) { continue; }
                        catch { return; }
                        byte[] m = new byte[d.Length + 2];
                        m[0] = (byte)(d.Length >> 8); m[1] = (byte)d.Length;
                        d.CopyTo(m, 2);
                        try { s.Write(m, 0, m.Length); } catch { return; }
                    }
                });
                back.IsBackground = true;
                back.Start();
                try {
                    BinaryReader r = new BinaryReader(s);
                    while (true) {
                        byte[] head = r.ReadBytes(2);
                        if (head.Length < 2) break;
                        byte[] d = r.ReadBytes(head[0] << 8 | head[1]);
                        try { u.Send(d, d.Length); } catch (SocketException) { }
                    }
                } catch (IOException) { }
                c.Close(); u.Close();
            }
        });
        t.IsBackground = true;
        t.Start();
    }
}
'@
