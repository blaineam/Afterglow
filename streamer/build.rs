fn main() {
    println!("cargo:rerun-if-changed=native/mac.m");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        cc::Build::new().file("native/mac.m").flag("-fobjc-arc").flag("-Wall").flag("-mmacosx-version-min=14.0").compile("agmac");
        for f in ["AppKit", "ApplicationServices", "CoreMedia", "CoreVideo", "ScreenCaptureKit", "VideoToolbox", "CoreGraphics", "Foundation"] {
            println!("cargo:rustc-link-lib=framework={f}");
        }
    }
}
