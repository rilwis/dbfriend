use std::{env, fs, path::Path};

fn main() {
    for file in ["../mac/Resources/Info.plist", "update-key.bin", "app.manifest", "icon.ico"] {
        println!("cargo:rerun-if-changed={file}");
    }
    for name in ["APP_VERSION", "APP_FEED", "APP_UPDATE_KEY"] {
        println!("cargo:rerun-if-env-changed={name}");
    }
    // Both apps share one version, so one GitHub release updates both, and one copyright.
    let plist = fs::read_to_string("../mac/Resources/Info.plist").unwrap();
    let value = |key: &str| {
        let rest = plist.split(&format!("<key>{key}</key>")).nth(1).unwrap();
        rest.split("<string>").nth(1).unwrap().split('<').next().unwrap().to_string()
    };
    let version = env::var("APP_VERSION").unwrap_or_else(|_| value("CFBundleShortVersionString"));
    let copyright = value("NSHumanReadableCopyright").replace("YEAR", &year());
    println!("cargo:rustc-env=APP_VERSION={version}");

    // The update test signs with its own key.
    let out = env::var("OUT_DIR").unwrap();
    let out = Path::new(&out);
    let key = env::var("APP_UPDATE_KEY").unwrap_or("update-key.bin".into());
    fs::write(out.join("copyright.txt"), &copyright).unwrap();
    fs::copy(key, out.join("update-key.bin")).unwrap();

    if env::var("CARGO_CFG_WINDOWS").is_ok() {
        let file = out.join("app.res");
        fs::write(&file, resources(&version, &copyright.replace('\n', ", "))).unwrap();
        println!("cargo:rustc-link-arg={}", file.display());
    }
}

/// The year of the build. Cargo has no clock of its own, and std has no calendar.
fn year() -> String {
    let days = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() / 86_400;
    (1970 + (days * 400 + 200) / 146_097).to_string()
}

/// A compiled resource file: the icon, the manifest and the version. Written here so that no Windows SDK is needed.
fn resources(version: &str, copyright: &str) -> Vec<u8> {
    let mut out = Vec::new();
    entry(&mut out, 0, 0, &[]);
    let icon = fs::read("icon.ico").unwrap();
    let count = u16::from_le_bytes([icon[4], icon[5]]) as usize;
    let mut group = icon[..6].to_vec();
    for i in 0..count {
        let e = &icon[6 + i * 16..22 + i * 16];
        let int = |at: usize| u32::from_le_bytes(e[at..at + 4].try_into().unwrap()) as usize;
        entry(&mut out, 3, i as u16 + 1, &icon[int(12)..int(12) + int(8)]);
        group.extend(&e[..12]);
        group.extend((i as u16 + 1).to_le_bytes());
    }
    entry(&mut out, 14, 1, &group);
    entry(&mut out, 24, 1, &fs::read("app.manifest").unwrap());

    let mut n = version.split('.').map(|n| n.parse::<u32>().unwrap_or(0));
    let mut next = || n.next().unwrap_or(0);
    let (high, low) = (next() << 16 | next(), next() << 16 | next());
    let fixed: Vec<u8> = [0xFEEF04BD, 0x10000, high, low, high, low, 0x3F, 0, 0x40004, 1, 0, 0, 0].iter().flat_map(|v: &u32| v.to_le_bytes()).collect();
    let strings = [("FileDescription", "DBFriend"), ("ProductName", "DBFriend"), ("FileVersion", version), ("ProductVersion", version), ("LegalCopyright", copyright)];
    let strings = strings.iter().map(|(k, v)| block(k, true, &wide(v), &[])).collect::<Vec<_>>();
    let children = [
        block("StringFileInfo", true, &[], &[block("040904B0", true, &[], &strings)]),
        block("VarFileInfo", true, &[], &[block("Translation", false, &[9, 4, 0xB0, 4], &[])]),
    ];
    entry(&mut out, 16, 1, &block("VS_VERSION_INFO", false, &fixed, &children));
    out
}

fn wide(s: &str) -> Vec<u8> {
    s.encode_utf16().chain([0]).flat_map(u16::to_le_bytes).collect()
}

fn align(v: &mut Vec<u8>) {
    v.resize(v.len().next_multiple_of(4), 0);
}

fn entry(out: &mut Vec<u8>, kind: u16, id: u16, data: &[u8]) {
    out.extend((data.len() as u32).to_le_bytes());
    out.extend(32u32.to_le_bytes());
    for v in [0xFFFF, kind, 0xFFFF, id] {
        out.extend(v.to_le_bytes());
    }
    out.extend(0u32.to_le_bytes());
    for v in [if kind == 0 { 0 } else { 0x1030u16 }, if kind == 0 { 0 } else { 0x409 }] {
        out.extend(v.to_le_bytes());
    }
    out.extend([0; 8]);
    out.extend(data);
    align(out);
}

/// One block of a version resource. The length of text is counted in characters.
fn block(key: &str, text: bool, value: &[u8], children: &[Vec<u8>]) -> Vec<u8> {
    let mut b = vec![0; 2];
    b.extend((if text { value.len() / 2 } else { value.len() } as u16).to_le_bytes());
    b.extend((text as u16).to_le_bytes());
    b.extend(wide(key));
    align(&mut b);
    b.extend(value);
    for c in children {
        align(&mut b);
        b.extend(c);
    }
    let len = b.len() as u16;
    b[..2].copy_from_slice(&len.to_le_bytes());
    b
}
