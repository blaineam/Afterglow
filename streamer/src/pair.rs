//! What is kept between runs: this computer's key and the phones allowed to connect. And the
//! code a phone reads off the screen to be allowed.
use crate::crypto::Keys;
use crate::wire;
use std::fs;
use std::io::{self, Write};
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq)]
pub struct Phone {
    pub key: [u8; 32],
    pub name: String,
}

pub struct Store {
    path: Option<PathBuf>,
    pub keys: Keys,
    pub phones: Vec<Phone>,
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex<const N: usize>(s: &str) -> Option<[u8; N]> {
    if s.len() != 2 * N || !s.is_ascii() {
        return None;
    }
    let mut out = [0u8; N];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(out)
}

impl Store {
    /// For tests: nothing on disk.
    pub fn memory() -> Store {
        Store { path: None, keys: Keys::new(), phones: vec![] }
    }

    pub fn open(folder: &Path) -> io::Result<Store> {
        fs::create_dir_all(folder)?;
        let path = folder.join("streamer.txt");
        let bad = || io::Error::new(io::ErrorKind::InvalidData, format!("{} can't be read", path.display()));
        let text = match fs::read_to_string(&path) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let s = Store { path: Some(path), keys: Keys::new(), phones: vec![] };
                s.save()?;
                return Ok(s);
            }
            Err(e) => return Err(e),
        };
        let (mut private, mut public, mut phones) = (None, None, vec![]);
        for line in text.lines() {
            let mut parts = line.splitn(3, ' ');
            match (parts.next(), parts.next(), parts.next()) {
                (Some("private"), Some(k), _) => private = unhex(k),
                (Some("public"), Some(k), _) => public = unhex(k),
                (Some("phone"), Some(k), name) => phones.push(Phone { key: unhex(k).ok_or_else(bad)?, name: wire::clean(name.unwrap_or("").as_bytes()) }),
                _ => {}
            }
        }
        let (Some(private), Some(public)) = (private, public) else { return Err(bad()) };
        Ok(Store { path: Some(path), keys: Keys { private, public }, phones })
    }

    pub fn save(&self) -> io::Result<()> {
        let Some(path) = &self.path else { return Ok(()) };
        let mut text = format!("private {}\npublic {}\n", hex(&self.keys.private), hex(&self.keys.public));
        for p in &self.phones {
            text += &format!("phone {} {}\n", hex(&p.key), p.name);
        }
        // Written beside and moved over, readable by this user alone from the start.
        let new = path.with_extension("new");
        let _ = fs::remove_file(&new);
        let mut o = fs::OpenOptions::new();
        o.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
        let mut f = o.open(&new)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        fs::rename(&new, path)
    }

    pub fn knows(&self, key: &[u8; 32]) -> bool {
        self.phones.iter().any(|p| p.key == *key)
    }

    pub fn allow(&mut self, key: [u8; 32], name: &str) -> io::Result<()> {
        self.phones.retain(|p| p.key != key);
        self.phones.push(Phone { key, name: name.to_string() });
        self.save()
    }

    pub fn forget_all(&mut self) -> io::Result<()> {
        self.phones.clear();
        self.save()
    }
}

/// Where a computer is and how to be allowed in: what the code on its screen says.
#[derive(Clone, Debug, PartialEq)]
pub struct Invitation {
    pub host: [u8; 32],
    pub secret: [u8; 16],
    pub addresses: Vec<SocketAddr>,
}

impl Invitation {
    pub fn link(&self) -> String {
        let a: Vec<String> = self.addresses.iter().map(|a| a.to_string()).collect();
        format!("afterglow-pc:1/{}/{}/{}", hex(&self.host), hex(&self.secret), a.join(","))
    }

    pub fn parse(link: &str) -> Option<Invitation> {
        let mut p = link.trim().strip_prefix("afterglow-pc:1/")?.split('/');
        let (host, secret) = (unhex(p.next()?)?, unhex(p.next()?)?);
        let addresses: Vec<SocketAddr> = p.next()?.split(',').take(8).filter_map(|a| a.parse().ok()).collect();
        (!addresses.is_empty()).then_some(Invitation { host, secret, addresses })
    }
}

/// This computer's own addresses that a phone could use: the one on the home network, and
/// Tailscale's if it is running. Connecting a UDP socket sends nothing; it only picks a route.
pub fn addresses(port: u16) -> Vec<SocketAddr> {
    let mut out: Vec<SocketAddr> = vec![];
    for (from, to) in [("0.0.0.0:0", "192.0.2.1:9"), ("0.0.0.0:0", "100.100.100.100:9"), ("[::]:0", "[2001:db8::1]:9")] {
        let Ok(s) = UdpSocket::bind(from) else { continue };
        if s.connect(to).is_err() { continue }
        let Ok(a) = s.local_addr() else { continue };
        let ip: IpAddr = a.ip();
        if !ip.is_loopback() && !ip.is_unspecified() && !out.iter().any(|x| x.ip() == ip) {
            out.push(SocketAddr::new(ip, port));
        }
    }
    out
}

/// The code as text, dark modules drawn as spaces for a dark terminal.
pub fn code(link: &str) -> String {
    match qrcode::QrCode::with_error_correction_level(link, qrcode::EcLevel::L) {
        Ok(c) => c.render::<qrcode::render::unicode::Dense1x2>()
            .dark_color(qrcode::render::unicode::Dense1x2::Dark).light_color(qrcode::render::unicode::Dense1x2::Light).build(),
        Err(_) => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invitations_read_back() {
        let i = Invitation { host: crate::random(), secret: crate::random(), addresses: vec!["192.168.1.5:47811".parse().unwrap(), "[fd7a::1]:47811".parse().unwrap()] };
        assert_eq!(Invitation::parse(&i.link()), Some(i.clone()));
        assert!(code(&i.link()).lines().count() < 45);
        for bad in ["", "afterglow-pc:1/zz/00/1.1.1.1:1", "afterglow-pc:1/é", "https://example.com"] {
            assert_eq!(Invitation::parse(bad), None);
        }
    }

    #[test]
    fn the_store_is_private_and_lasts() {
        let folder = std::env::temp_dir().join(format!("afterglow-test-{}", hex(&crate::random::<6>())));
        let mut s = Store::open(&folder).unwrap();
        s.allow([7; 32], "My phone").unwrap();
        let t = Store::open(&folder).unwrap();
        assert_eq!(t.keys.public, s.keys.public);
        assert_eq!(t.phones, s.phones);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(fs::metadata(folder.join("streamer.txt")).unwrap().permissions().mode() & 0o777, 0o600);
        }
        fs::remove_dir_all(folder).unwrap();
    }
}
