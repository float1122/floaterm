import Darwin
import Foundation

/// Decides whether the embedded tagger URL may be handed to `mem`. `pickFreePort` closes its probe
/// socket before llama-server binds, so another local process could take the port first. Memory
/// text and the key only go out once the port is proven to be our child's (libproc reads the child's
/// own sockets) and the server enforces our key.
enum FloatTaggerTrust {
    enum Verdict: Equatable {
        case publish
        case reject(String)
    }

    /// `owns(pid, port)` is `isListening` in the app; tests pass a stub.
    static func verdict(childPID: pid_t, running: Bool, port: Int, keyedStatus: Int?, anonymousStatus: Int?,
                        owns: (pid_t, Int) -> Bool) -> Verdict {
        guard running else { return .reject("server exited") }
        guard owns(childPID, port) else { return .reject("port \(port) is not held by pid \(childPID)") }
        guard keyedStatus == 200 else { return .reject("keyed probe got \(statusText(keyedStatus))") }
        guard anonymousStatus == 401 else { return .reject("unkeyed probe got \(statusText(anonymousStatus))") }
        return .publish
    }

    private static func statusText(_ status: Int?) -> String {
        status.map { "HTTP \($0)" } ?? "no answer"
    }

    /// True when `pid` itself holds a TCP socket listening on 127.0.0.1:`port`.
    /// Reads only that process's descriptors, so a listener in any other process never counts.
    static func isListening(pid: pid_t, port: Int) -> Bool {
        let fdSize = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        // Room for descriptors opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / fdSize + 16)
        let filled = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return false }
        return fds.prefix(Int(filled) / fdSize).contains { fd in
            fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) && socketListens(pid: pid, fd: fd.proc_fd, port: port)
        }
    }

    private static func socketListens(pid: pid_t, fd: Int32, port: Int) -> Bool {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { return false }
        let socket = info.psi
        guard socket.soi_family == AF_INET, socket.soi_kind == SOCKINFO_TCP else { return false }
        let tcp = socket.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN else { return false }
        let local = tcp.tcpsi_ini
        let localPort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: local.insi_lport)))
        let localAddr = local.insi_laddr.ina_46.i46a_addr4.s_addr
        return localPort == port && localAddr == inet_addr("127.0.0.1")
    }

    /// GET /v1/models with and without the key. Calls back on an arbitrary queue.
    static func probe(baseURL: String, key: String, done: @escaping @Sendable (_ keyed: Int?, _ anonymous: Int?) -> Void) {
        guard let url = URL(string: baseURL + "/v1/models") else {
            done(nil, nil)
            return
        }
        var keyed = URLRequest(url: url)
        keyed.timeoutInterval = 5
        keyed.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        var anonymous = URLRequest(url: url)
        anonymous.timeoutInterval = 5
        status(of: keyed) { keyedStatus in
            status(of: anonymous) { anonymousStatus in done(keyedStatus, anonymousStatus) }
        }
    }

    private static func status(of request: URLRequest, done: @escaping @Sendable (Int?) -> Void) {
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { _, response, _ in
            session.finishTasksAndInvalidate()
            done((response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }
}
