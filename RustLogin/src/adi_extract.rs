//! Extract CoreADI.dll from Apple's iTunes64Setup.exe, on device.
//! Shape: exe -> embedded LZX cabinet -> iTunes64.msi -> CFB streams
//! that are cabinets -> file whose size+SHA-256 match the pin in
//! adi.json. Nothing is trusted by name; the hash decides.
use sha2::{Digest, Sha256};
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};

struct OffsetReader { inner: File, base: u64, pos: u64 }
impl Read for OffsetReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.inner.seek(SeekFrom::Start(self.base + self.pos))?;
        let n = self.inner.read(buf)?;
        self.pos += n as u64;
        Ok(n)
    }
}
impl Seek for OffsetReader {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        self.pos = match pos {
            SeekFrom::Start(p) => p,
            SeekFrom::Current(d) => (self.pos as i64 + d) as u64,
            SeekFrom::End(d) => {
                let len = self.inner.metadata()?.len().saturating_sub(self.base);
                (len as i64 + d) as u64
            }
        };
        Ok(self.pos)
    }
}

fn find_signature(file: &mut File, sig: &[u8]) -> io::Result<Option<u64>> {
    let mut buf = vec![0u8; 1 << 20];
    let mut carry: Vec<u8> = Vec::new();
    let mut offset: u64 = 0;
    file.seek(SeekFrom::Start(0))?;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 { return Ok(None); }
        let mut chunk = carry.clone();
        chunk.extend_from_slice(&buf[..n]);
        if let Some(i) = chunk.windows(sig.len()).position(|w| w == sig) {
            return Ok(Some(offset - carry.len() as u64 + i as u64));
        }
        let keep = sig.len() - 1;
        carry = chunk[chunk.len().saturating_sub(keep)..].to_vec();
        offset += n as u64;
    }
}

// ---- Minimal CFB (MSI) reader: regular FAT streams only ----
struct Cfb { file: File, sector: usize, fat: Vec<u32> }
impl Cfb {
    fn open(mut file: File) -> Result<Self, String> {
        let mut hdr = [0u8; 512];
        file.read_exact(&mut hdr).map_err(|e| e.to_string())?;
        if hdr[..8] != [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] {
            return Err("not an MSI/CFB file".into());
        }
        let u16at = |o: usize| u16::from_le_bytes([hdr[o], hdr[o + 1]]);
        let u32at = |o: usize| u32::from_le_bytes([hdr[o], hdr[o + 1], hdr[o + 2], hdr[o + 3]]);
        let sector = 1usize << u16at(30);
        if !(512..=4096).contains(&sector) { return Err("bad CFB sector size".into()); }
        let mut difat: Vec<u32> = (0..109).map(|i| u32at(76 + i * 4))
            .filter(|&s| s < 0xFFFF_FFFA).collect();
        let mut next = u32at(68);
        let mut guard = 0;
        while next < 0xFFFF_FFFA && guard < 1024 {
            guard += 1;
            let data = Self::read_sector(&mut file, sector, next)?;
            let per = sector / 4 - 1;
            for i in 0..per {
                let s = u32::from_le_bytes([data[i*4], data[i*4+1], data[i*4+2], data[i*4+3]]);
                if s < 0xFFFF_FFFA { difat.push(s); }
            }
            next = u32::from_le_bytes([data[per*4], data[per*4+1], data[per*4+2], data[per*4+3]]);
        }
        let mut fat = Vec::new();
        for sid in difat {
            let data = Self::read_sector(&mut file, sector, sid)?;
            for i in 0..sector / 4 {
                fat.push(u32::from_le_bytes([data[i*4], data[i*4+1], data[i*4+2], data[i*4+3]]));
            }
        }
        Ok(Self { file, sector, fat })
    }
    fn read_sector(file: &mut File, sector: usize, sid: u32) -> Result<Vec<u8>, String> {
        let mut buf = vec![0u8; sector];
        file.seek(SeekFrom::Start((sid as u64 + 1) * sector as u64)).map_err(|e| e.to_string())?;
        file.read_exact(&mut buf).map_err(|e| e.to_string())?;
        Ok(buf)
    }
    fn chain(&mut self, start: u32, size: u64, out: &mut dyn Write) -> Result<(), String> {
        let mut sid = start;
        let mut left = size;
        let mut guard = 0usize;
        while sid < 0xFFFF_FFFA && left > 0 {
            guard += 1;
            if guard > self.fat.len() + 1 { return Err("CFB chain loop".into()); }
            let data = Self::read_sector(&mut self.file, self.sector, sid)?;
            let take = (left as usize).min(self.sector);
            out.write_all(&data[..take]).map_err(|e| e.to_string())?;
            left -= take as u64;
            sid = *self.fat.get(sid as usize).ok_or("CFB FAT out of range")?;
        }
        if left > 0 { return Err("CFB stream truncated".into()); }
        Ok(())
    }
    /// (start_sector, size) for every stream entry.
    fn streams(&mut self) -> Result<Vec<(u32, u64)>, String> {
        let mut hdr = [0u8; 512];
        self.file.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        self.file.read_exact(&mut hdr).map_err(|e| e.to_string())?;
        let first_dir = u32::from_le_bytes([hdr[48], hdr[49], hdr[50], hdr[51]]);
        let mut dir: Vec<u8> = Vec::new();
        // Directory size unknown: walk chain collecting whole sectors.
        let mut sid = first_dir;
        let mut guard = 0usize;
        while sid < 0xFFFF_FFFA {
            guard += 1;
            if guard > self.fat.len() + 1 { return Err("CFB dir loop".into()); }
            dir.extend_from_slice(&Self::read_sector(&mut self.file, self.sector, sid)?);
            sid = *self.fat.get(sid as usize).ok_or("CFB FAT out of range")?;
        }
        let mut out = Vec::new();
        for entry in dir.chunks_exact(128) {
            if entry[66] != 2 { continue; } // stream only
            let start = u32::from_le_bytes([entry[116], entry[117], entry[118], entry[119]]);
            let size = u64::from_le_bytes(entry[120..128].try_into().unwrap());
            if size >= 4096 { out.push((start, size)); }
        }
        Ok(out)
    }
}

fn hash_file(path: &Path) -> Result<String, String> {
    let mut f = File::open(path).map_err(|e| e.to_string())?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 { break; }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

fn extract(installer: &Path, output: &Path, want_sha: &str, want_size: u64) -> Result<(), String> {
    let tmp = std::env::temp_dir().join(format!("eili-adi-extract-{}", std::process::id()));
    std::fs::create_dir_all(&tmp).map_err(|e| e.to_string())?;
    let result = extract_inner(installer, output, want_sha, want_size, &tmp);
    let _ = std::fs::remove_dir_all(&tmp);
    result
}

fn extract_inner(installer: &Path, output: &Path, want_sha: &str, want_size: u64, tmp: &Path) -> Result<(), String> {
    // 1. exe -> iTunes64.msi
    let mut exe = File::open(installer).map_err(|e| e.to_string())?;
    let cab_off = find_signature(&mut exe, b"MSCF").map_err(|e| e.to_string())?
        .ok_or("installer has no embedded cabinet")?;
    let reader = OffsetReader { inner: exe, base: cab_off, pos: 0 };
    let mut cabinet = cab::Cabinet::new(reader).map_err(|e| e.to_string())?;
    let msi_path: PathBuf = tmp.join("iTunes64.msi");
    {
        let mut src = cabinet.read_file("iTunes64.msi").map_err(|e| e.to_string())?;
        let mut dst = File::create(&msi_path).map_err(|e| e.to_string())?;
        io::copy(&mut src, &mut dst).map_err(|e| e.to_string())?;
    }
    drop(cabinet);
    // 2. MSI CFB streams that are cabinets -> size+hash match wins.
    let msi = File::open(&msi_path).map_err(|e| e.to_string())?;
    let mut cfb = Cfb::open(msi)?;
    let streams = cfb.streams()?;
    for (i, (start, size)) in streams.iter().enumerate() {
        let cab_path = tmp.join(format!("stream{i}.cab"));
        {
            let mut dst = File::create(&cab_path).map_err(|e| e.to_string())?;
            if cfb.chain(*start, *size, &mut dst).is_err() { continue; }
        }
        let Ok(mut cab_file) = File::open(&cab_path) else { continue };
        let mut magic = [0u8; 4];
        if cab_file.read_exact(&mut magic).is_err() || &magic != b"MSCF" { continue; }
        cab_file.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        let Ok(mut cabinet) = cab::Cabinet::new(cab_file) else { continue };
        let names: Vec<String> = cabinet.folder_entries()
            .flat_map(|f| f.file_entries().map(|e| (e.name().to_string(), e.uncompressed_size() as u64)).collect::<Vec<_>>())
            .filter(|(_, s)| *s == want_size)
            .map(|(n, _)| n).collect();
        for name in names {
            let cand = tmp.join("candidate.dll");
            {
                let Ok(mut src) = cabinet.read_file(&name) else { continue };
                let Ok(mut dst) = File::create(&cand) else { continue };
                if io::copy(&mut src, &mut dst).is_err() { continue; }
            }
            if hash_file(&cand)? == want_sha.to_lowercase() {
                if let Some(parent) = output.parent() {
                    std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
                }
                std::fs::copy(&cand, output).map_err(|e| e.to_string())?;
                return Ok(());
            }
        }
    }
    Err("CoreADI.dll matching the pinned size/SHA-256 not found in installer".into())
}

/// JSON in: {installerPath, outputPath, sha256, sizeBytes}
/// JSON out: {"ok":true} or {"error":"..."}; free with eili_adi_x86_free.
#[no_mangle]
pub extern "C" fn eili_adi_extract_windows(request_json: *const c_char) -> *mut c_char {
    let out = (|| -> Result<serde_json::Value, String> {
        if request_json.is_null() { return Err("null request".into()); }
        let text = unsafe { CStr::from_ptr(request_json) }.to_str().map_err(|e| e.to_string())?;
        let req: serde_json::Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
        let get = |k: &str| req.get(k).and_then(|v| v.as_str()).ok_or(format!("missing {k}"));
        let size = req.get("sizeBytes").and_then(|v| v.as_u64()).ok_or("missing sizeBytes")?;
        extract(Path::new(get("installerPath")?), Path::new(get("outputPath")?), get("sha256")?, size)?;
        Ok(serde_json::json!({"ok": true}))
    })();
    let value = match out {
        Ok(v) => v,
        Err(e) => serde_json::json!({"error": e}),
    };
    CString::new(value.to_string()).unwrap_or_else(|_| CString::new("{\"error\":\"encoding\"}").unwrap()).into_raw()
}
