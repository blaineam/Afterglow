//! The program that runs on the computer.
use afterglow_streamer::{host::{Host, PORT}, input, pair::{self, Store}, source};
use std::io::BufRead;
use std::net::SocketAddr;
use std::path::PathBuf;

const HELP: &str = "Afterglow Streamer: this computer's screen, sound and controllers in Afterglow XR.

  afterglow-streamer             show a pairing code if no phone is paired, then wait
  afterglow-streamer --pair      show a pairing code for one more phone
  afterglow-streamer --forget    forget every paired phone, then exit

  --text          show the pairing code as text too
  --view-only     ignore the phone's controllers, keyboard and mouse
  --port N        another UDP port than 47811
  --folder PATH   where the key and the paired phones are kept";

fn folder() -> Option<PathBuf> {
    let v = |n: &str| std::env::var_os(n).filter(|v| !v.is_empty()).map(PathBuf::from);
    if cfg!(windows) {
        v("APPDATA").map(|p| p.join("Afterglow Streamer"))
    } else if cfg!(target_os = "macos") {
        v("HOME").map(|p| p.join("Library/Application Support/Afterglow Streamer"))
    } else {
        v("XDG_CONFIG_HOME").or_else(|| v("HOME").map(|p| p.join(".config"))).map(|p| p.join("afterglow-streamer"))
    }
}

fn name() -> String {
    let n = std::env::var("COMPUTERNAME").ok().or_else(|| {
        let o = std::process::Command::new("hostname").output().ok()?;
        String::from_utf8(o.stdout).ok()
    });
    n.map(|n| n.trim().trim_end_matches(".local").to_string()).filter(|n| !n.is_empty()).unwrap_or_else(|| "Computer".into())
}

fn run() -> Result<(), String> {
    let (mut pairing, mut text, mut forget, mut view, mut pattern, mut port, mut path) = (false, false, false, false, false, PORT, folder());
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--pair" => pairing = true,
            "--text" => text = true,
            "--forget" => forget = true,
            "--view-only" => view = true,
            "--pattern" => pattern = true,
            "--port" => port = args.next().and_then(|p| p.parse().ok()).ok_or("--port needs a number")?,
            "--folder" => path = Some(args.next().ok_or("--folder needs a path")?.into()),
            "-h" | "--help" => { println!("{HELP}"); return Ok(()) }
            other => return Err(format!("{other} isn't an option. Try --help.")),
        }
    }
    let mut store = Store::open(&path.ok_or("No home folder; use --folder.")?).map_err(|e| e.to_string())?;
    if forget {
        println!("{} phones forgotten.", store.phones.len());
        return store.forget_all().map_err(|e| e.to_string());
    }
    let open = if pattern {
        #[cfg(feature = "software-encoder")]
        { Some(Box::new(source::software::open) as source::Open) }
        #[cfg(not(feature = "software-encoder"))]
        { return Err("This build has no test picture.".into()) }
    } else {
        source::screen()
    };
    let open = open.ok_or("Showing the screen isn't written for this system yet.")?;
    let sink = if view { Box::new(input::Nothing) } else { input::system() };
    let host = Host::new(SocketAddr::from(([0, 0, 0, 0], port)), &name(), store, open, sink)
        .map_err(|e| format!("Port {port} can't be used: {e}"))?;
    let invite = {
        let host = host.clone();
        move || {
            let i = host.invite();
            println!("\n{}\nIn Afterglow XR open Computer and look at this code. It works once, for five minutes.", pair::code(&i.link()));
            if text { println!("{}", i.link()) }
        }
    };
    if pairing || host.phones() == 0 { invite() } else { println!("{} phones paired. Press Return for a code to pair another.", host.phones()) }
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            if line.is_err() { break }
            invite();
        }
    });
    host.run();
    Ok(())
}

fn main() {
    if let Err(e) = run() {
        eprintln!("{e}");
        std::process::exit(1);
    }
}
