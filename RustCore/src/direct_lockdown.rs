//! Direct (no relay, no VPN) Classic lockdown connections to this iPhone.
//!
//! On iOS the app can reach its own lockdownd over a local network interface
//! (Wi-Fi or the personal-hotspot bridge): a Classic pairing record is enough.
//! A plain `TcpStream::connect("127.0.0.1:62078")` is refused with `EPERM`
//! (Operation not permitted), so, as `DirectLockdownTransport` in Swift does,
//! every connection is opened on an `AF_INET6` dual-stack socket bound to the
//! device's own IPv4 address (`::ffff:<local_ipv4>:0`) and routed through
//! `lo0`, then connected to `::ffff:<local_ipv4>:<port>`.
//!
//! `DirectLockdownProvider` implements [`IdeviceProvider`], so the handle it is
//! boxed into works with every idevice service (`afc_client_connect`,
//! `installation_proxy_connect`, `misagent_connect`, ...). The dynamic service
//! ports lockdownd's `StartService` returns go through the same `connect(port)`
//! path and therefore get the same socket treatment.

use std::future::Future;
use std::io;
use std::net::Ipv4Addr;
use std::pin::Pin;
use std::time::{Duration, Instant};

use idevice::pairing_file::PairingFile;
use idevice::provider::IdeviceProvider;
use idevice::{Idevice, IdeviceError};
use tokio::net::TcpStream;

/// How long a single port connect may take before it fails.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);

/// Classic TCP provider that dials the device's own Wi-Fi/hotspot address
/// through a loopback-bound dual-stack socket, without a local relay or VPN.
#[derive(Debug)]
pub struct DirectLockdownProvider {
    /// This device's IPv4 address on the local interface used to reach lockdownd.
    local_ipv4: Ipv4Addr,
    /// Classic lockdown pairing record for the device.
    pairing_file: PairingFile,
    /// Label identifying this connection.
    label: String,
}

impl IdeviceProvider for DirectLockdownProvider {
    fn connect(
        &self,
        port: u16,
    ) -> Pin<Box<dyn Future<Output = Result<Idevice, IdeviceError>> + Send>> {
        let local_ipv4 = self.local_ipv4;
        let label = self.label.clone();
        Box::pin(async move {
            let stream = tokio::task::spawn_blocking(move || {
                connect_blocking(local_ipv4, port, CONNECT_TIMEOUT)
            })
            .await
            .map_err(|e| {
                IdeviceError::InternalError(format!("direct lockdown connect task failed: {e}"))
            })??;
            // tokio's TcpStream requires a non-blocking std socket; the socket
            // was put in non-blocking mode before connect and stays that way.
            stream.set_nonblocking(true)?;
            let stream = TcpStream::from_std(stream)?;
            Ok(Idevice::new(Box::new(stream), label))
        })
    }

    fn label(&self) -> &str {
        &self.label
    }

    fn get_pairing_file(
        &self,
    ) -> Pin<Box<dyn Future<Output = Result<PairingFile, IdeviceError>> + Send>> {
        let pairing_file = self.pairing_file.clone();
        Box::pin(async move { Ok(pairing_file) })
    }
}

/// `::ffff:<ipv4>` sockaddr_in6 for binding (port 0) or connecting.
fn mapped_sockaddr(ipv4: Ipv4Addr, port: u16) -> libc::sockaddr_in6 {
    // SAFETY: sockaddr_in6 is a plain-old-data C struct; zero is a valid
    // initialiser (sin6_family/port/addr are set below).
    let mut addr: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
    #[cfg(target_vendor = "apple")]
    {
        addr.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
    }
    addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
    addr.sin6_port = port.to_be();
    let octets = ipv4.octets();
    addr.sin6_addr.s6_addr = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, octets[0], octets[1], octets[2], octets[3],
    ];
    addr
}

/// Opens one TCP connection to `local_ipv4:port` on a dual-stack socket bound
/// to `::ffff:<local_ipv4>:0` and routed through lo0, returning it in
/// non-blocking mode for tokio.
fn connect_blocking(
    local_ipv4: Ipv4Addr,
    port: u16,
    timeout: Duration,
) -> io::Result<std::net::TcpStream> {
    #[cfg(unix)]
    use std::os::fd::FromRawFd;

    // SAFETY: every libc call below is checked; the fd is closed on any error
    // path and handed to `std::net::TcpStream` (which owns it) on success.
    unsafe {
        let fd = libc::socket(libc::AF_INET6, libc::SOCK_STREAM, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        match configure_and_connect(fd, local_ipv4, port, timeout) {
            Ok(()) => Ok(<std::net::TcpStream as FromRawFd>::from_raw_fd(fd)),
            Err(e) => {
                libc::close(fd);
                Err(e)
            }
        }
    }
}

/// # Safety
/// `fd` must be a fresh, open IPv6 TCP socket.
unsafe fn configure_and_connect(
    fd: libc::c_int,
    local_ipv4: Ipv4Addr,
    port: u16,
    timeout: Duration,
) -> io::Result<()> {
    // Dual-stack socket: the addresses used are IPv4-mapped IPv6.
    let v6_only: libc::c_int = 0;
    setsockopt_checked(fd, libc::IPPROTO_IPV6, libc::IPV6_V6ONLY, &v6_only)?;

    #[cfg(target_vendor = "apple")]
    {
        // Never raise SIGPIPE on a closed socket; tokio expects plain errors.
        let no_sigpipe: libc::c_int = 1;
        setsockopt_checked(fd, libc::SOL_SOCKET, libc::SO_NOSIGPIPE, &no_sigpipe)?;

        // Route through lo0, as DirectLockdownTransport does on the Swift side:
        // bound to this iPhone's own Wi-Fi/hotspot address, iOS accepts the
        // connection on its local lockdownd.
        let lo0 = libc::if_nametoindex(b"lo0\0".as_ptr() as *const libc::c_char);
        if lo0 == 0 {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                "loopback interface lo0 not found",
            ));
        }
        let if_index: libc::c_uint = lo0;
        setsockopt_checked(fd, libc::IPPROTO_IPV6, libc::IPV6_BOUND_IF, &if_index)?;
    }

    let source = mapped_sockaddr(local_ipv4, 0);
    let bind_result = libc::bind(
        fd,
        &source as *const libc::sockaddr_in6 as *const libc::sockaddr,
        std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
    );
    if bind_result != 0 {
        return Err(io::Error::last_os_error());
    }

    let flags = libc::fcntl(fd, libc::F_GETFL, 0);
    if flags < 0 {
        return Err(io::Error::last_os_error());
    }
    if libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0 {
        return Err(io::Error::last_os_error());
    }

    let destination = mapped_sockaddr(local_ipv4, port);
    let connect_result = libc::connect(
        fd,
        &destination as *const libc::sockaddr_in6 as *const libc::sockaddr,
        std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
    );

    if connect_result != 0 {
        let err = io::Error::last_os_error();
        let in_progress = err
            .raw_os_error()
            .map(|code| code == libc::EINPROGRESS || code == libc::EINTR)
            .unwrap_or(false);
        if !in_progress {
            return Err(err);
        }

        // Wait for the non-blocking connect to finish, up to `timeout`.
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLOUT,
            revents: 0,
        };
        let deadline = Instant::now() + timeout;
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "connection timed out",
                ));
            }
            let timeout_ms = remaining.as_millis().min(i32::MAX as u128) as libc::c_int;
            let rc = libc::poll(&mut pfd, 1, timeout_ms);
            if rc > 0 {
                break;
            }
            if rc == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "connection timed out",
                ));
            }
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }

        let mut socket_error: libc::c_int = 0;
        let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        let rc = libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_ERROR,
            &mut socket_error as *mut libc::c_int as *mut libc::c_void,
            &mut len,
        );
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
        if socket_error != 0 {
            return Err(io::Error::from_raw_os_error(socket_error));
        }
    }

    Ok(())
}

/// # Safety
/// `fd` must be an open socket and `value` must be valid for `size_of::<T>()`
/// bytes that `setsockopt` accepts for `name`.
unsafe fn setsockopt_checked<T>(
    fd: libc::c_int,
    level: libc::c_int,
    name: libc::c_int,
    value: &T,
) -> io::Result<()> {
    let rc = libc::setsockopt(
        fd,
        level,
        name,
        value as *const T as *const libc::c_void,
        std::mem::size_of::<T>() as libc::socklen_t,
    );
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

// ---------------------------------------------------------------------------
// C FFI
// ---------------------------------------------------------------------------

/// Creates a Classic connection provider that reaches this device's lockdownd
/// directly over its local Wi-Fi/hotspot interface, with no relay or VPN.
///
/// `local_ipv4` is the device's own IPv4 address on that interface (for
/// example `"192.168.1.23"`). `pairing_file` is consumed on success (as with
/// `idevice_tcp_provider_new`) and left with the caller on error. `label` is
/// the connection label. On success `*provider` receives an
/// `IdeviceProviderHandle` that can be passed to `afc_client_connect`,
/// `installation_proxy_connect`, `misagent_connect` and the rest of the
/// idevice FFI, and freed with `idevice_provider_free`. Returns an
/// `IdeviceFfiError` on error (free with `idevice_error_free`), NULL on
/// success.
///
/// # Safety
/// `local_ipv4` and `label` must be valid NUL-terminated C strings;
/// `pairing_file` must be a handle from `idevice_pairing_file_read` (or
/// another constructor) that is not used again after a successful call;
/// `provider` must be a valid, non-null pointer to a location where the handle
/// will be stored.
#[no_mangle]
pub unsafe extern "C" fn si_direct_lockdown_provider_new(
    local_ipv4: *const std::ffi::c_char,
    pairing_file: *mut idevice_ffi::IdevicePairingFile,
    label: *const std::ffi::c_char,
    provider: *mut *mut idevice_ffi::provider::IdeviceProviderHandle,
) -> *mut idevice_ffi::IdeviceFfiError {
    if local_ipv4.is_null() || pairing_file.is_null() || label.is_null() || provider.is_null() {
        return idevice_ffi::ffi_err!(IdeviceError::FfiInvalidArg);
    }

    let local_ipv4 = match std::ffi::CStr::from_ptr(local_ipv4)
        .to_str()
        .ok()
        .and_then(|s| s.trim().parse::<Ipv4Addr>().ok())
    {
        Some(ip) => ip,
        None => return idevice_ffi::ffi_err!(IdeviceError::FfiInvalidArg),
    };

    let label = match std::ffi::CStr::from_ptr(label).to_str() {
        Ok(s) => s.to_string(),
        Err(_) => return idevice_ffi::ffi_err!(IdeviceError::FfiInvalidString),
    };

    // Consume the pairing file handle on success, like idevice_tcp_provider_new.
    let pairing_file = Box::from_raw(pairing_file).0;

    let direct = DirectLockdownProvider {
        local_ipv4,
        pairing_file,
        label,
    };

    let boxed = Box::new(idevice_ffi::provider::IdeviceProviderHandle(Box::new(
        direct,
    )));
    *provider = Box::into_raw(boxed);
    std::ptr::null_mut()
}
