use alloc::collections::BTreeSet;
#[cfg(target_os = "linux")]
use alloc::{
    string::{String, ToString as _},
    vec::Vec,
};
use core::{hint::cold_path, ptr::write};

#[cfg(target_os = "linux")]
use crate::sys::dup2;
use crate::{
    chunk::Chunk,
    dec::Bufs,
    error::fatal,
    io::{BufRead as _, BufReader, IsPipe as _, Read as _, Stdin, stdin},
    path::Path,
    pipeline::Pipeline,
    platform::Mmap,
    source::bad_fmt,
    worker::WorkPkg,
};
#[cfg(target_os = "linux")]
use crate::{
    chunk::get_resume,
    fs::{read, read_dir, read_link},
    process::{Command, Stdio, id},
};

// y4m file mapped, frames used in place
pub struct Y4mMap {
    map: Mmap,
    at: usize,
    // FRAME line included
    pub step: usize,
}

impl Y4mMap {
    // none if FRAME lines have parameters
    #[cold]
    #[inline(never)]
    pub fn open(path: &Path, raw: usize) -> Option<Self> {
        const FRAME: usize = b"FRAME\n".len();
        let map = Mmap::padded(path)?;
        let s = map.slice();
        let at = s.iter().position(|&c| c == b'\n')? + 1;
        let step = raw + FRAME;
        let ok = s.starts_with(b"YUV4MPEG2") && (s.len() - at).is_multiple_of(step);
        ok.then_some(Self {
            map,
            at: at + FRAME,
            step,
        })
    }

    pub const fn frame(&self, i: usize) -> *const u8 {
        unsafe { self.map.slice().as_ptr().add(self.at + i * self.step) }
    }

    pub fn load(&self, i: usize) {
        self.map.load(self.at + i * self.step, self.step);
    }

    pub fn unload(&self, i: usize, n: usize) {
        self.map.unload(self.at + i * self.step, n * self.step);
    }

    // packages get places of frames; at is 1st sample in frame
    pub fn chnks(
        &self,
        chnks: &[Chunk],
        skip: &BTreeSet<u16>,
        bufs: &Bufs,
        at: usize,
        pipe: &Pipeline,
        tx: &dyn Fn(*mut WorkPkg),
    ) {
        for c in chnks.iter().filter(|c| !skip.contains(&c.idx)) {
            let p = bufs.take();
            let k = unsafe { &mut *p };
            // last chunk of package is over
            self.unload(k.chnk.start, k.frame_cnt);
            k.set(
                *c,
                c.end - c.start,
                pipe.final_w as u32,
                pipe.final_h as u32,
            );
            // never dropped, packages leak
            unsafe {
                let f = self.frame(c.start).add(at).cast_mut();
                write(&raw mut k.yuv, Vec::from_raw_parts(f, 0, self.step));
            }
            tx(p);
            // ahead of encoder, in order of file
            for i in c.start..c.end {
                self.load(i);
            }
        }
    }
}

#[cold]
#[inline(never)]
pub fn is_pipe() -> bool {
    stdin().is_pipe()
}

pub struct Y4mInfo {
    pub width: u32,
    pub height: u32,
    pub is_10b: bool,
}

pub struct PipeReader {
    reader: BufReader<Stdin>,
    pub frame_sz: usize,
    pub start_idx: usize,
    frame_header: [u8; 6],
    discard: Vec<u8>,
}

impl PipeReader {
    pub fn buf(&self) -> &[u8] {
        self.reader.buffer()
    }

    pub fn read_frame(&mut self, dst: &mut [u8]) -> bool {
        if self.reader.read_exact(&mut self.frame_header).is_err() {
            return false;
        }
        self.reader.read_exact(dst).is_ok()
    }

    #[cold]
    #[inline(never)]
    pub fn skip_frames(&mut self, cnt: usize) {
        if self.discard.is_empty() {
            self.discard = vec![0u8; self.frame_sz];
        }
        for _ in 0..cnt {
            _ = self.reader.read_exact(&mut self.frame_header);
            _ = self.reader.read_exact(&mut self.discard);
        }
    }
}

#[cold]
#[inline(never)]
pub fn init_pipe(start_idx: usize) -> Option<(Y4mInfo, PipeReader)> {
    if !is_pipe() {
        return None;
    }
    cold_path();

    let stdin = stdin();
    let mut reader = BufReader::new(stdin);
    let mut header = String::new();
    _ = reader.read_line(&mut header);

    if !header.starts_with("YUV4MPEG2") {
        return None;
    }

    let mut width = 0;
    let mut height = 0;
    let mut is_10b = false;

    for part in header.split_whitespace() {
        if let Some(w) = part.strip_prefix('W') {
            width = w.parse().unwrap_or(0);
        } else if let Some(h) = part.strip_prefix('H') {
            height = h.parse().unwrap_or(0);
        } else if let Some(c) = part.strip_prefix('C') {
            is_10b = c.contains("p10");
            if !c.starts_with("420") || (!is_10b && c.contains("p1")) {
                bad_fmt();
            }
        }
    }

    if width == 0 || height == 0 {
        fatal("y4m: header has no frame size");
    }

    let frame_sz = width as usize * height as usize * 3 / 2 * if is_10b { 2 } else { 1 };
    let info = Y4mInfo {
        width,
        height,
        is_10b,
    };
    let pipe_reader = PipeReader {
        reader,
        frame_sz,
        start_idx,
        frame_header: [0u8; 6],
        discard: Vec::new(),
    };

    Some((info, pipe_reader))
}

#[cfg(target_os = "linux")]
pub fn vspipe_resume(chnks: &[Chunk], work_dir: &Path) -> Option<usize> {
    is_pipe().then_some(())?;
    let resume = get_resume(work_dir).filter(|r| !r.chnks_done.is_empty())?;
    let skip: Vec<u16> = resume.chnks_done.iter().map(|c| c.idx).collect();
    let (first, c0) = chnks
        .iter()
        .enumerate()
        .find(|&(_, c)| !skip.contains(&c.idx))?;
    let argv = vspipe_argv()?;
    let (prog, rest) = argv.split_first()?;
    let mut child = Command::new(prog)
        .args(rest)
        .arg("-s")
        .arg(c0.start.to_string())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    unsafe { dup2(child.stdout.take()?.as_raw_fd(), 0) };
    Some(first)
}

#[cfg(target_os = "linux")]
fn vspipe_argv() -> Option<Vec<String>> {
    let pipe = read_link("/proc/self/fd/0").ok()?;
    let me = id();
    read_dir("/proc").ok()?.flatten().find_map(|ent| {
        let dir = ent.path();
        let pid: u32 = dir.file_name()?.to_str()?.parse().ok()?;
        let shares = pid != me
            && read_dir(dir.join("fd"))
                .ok()?
                .flatten()
                .any(|fd| read_link(fd.path()).is_ok_and(|l| l == pipe));
        if !shares {
            return None;
        }
        let exe = read_link(dir.join("exe")).ok()?;
        if exe.file_name()?.to_str()? != "vspipe" {
            return None;
        }
        let mut argv: Vec<String> = read(dir.join("cmdline"))
            .ok()?
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).into_owned())
            .collect();
        *argv.first_mut()? = exe.to_string_lossy().into_owned();
        Some(argv)
    })
}
