// SPDX-License-Identifier: GPL-2.0-only
//! Minimal `unicorn-engine` API shim: only the surface adi-macos and
//! adi-windows use, implemented over the C libunicorn.a from the
//! self-built TCI XCFramework (x86 guest). Not a general binding.
use std::ffi::c_void;
use std::marker::PhantomData;
use std::os::raw::{c_char, c_int};

pub mod unicorn_const {
    use std::fmt;
    use std::ops::BitOr;
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Arch { X86 }
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Mode { MODE_64 }
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct Prot(pub u32);
    impl Prot {
        pub const NONE: Self = Self(0);
        pub const READ: Self = Self(1);
        pub const WRITE: Self = Self(2);
        pub const EXEC: Self = Self(4);
        pub const ALL: Self = Self(7);
    }
    impl BitOr for Prot {
        type Output = Self;
        fn bitor(self, rhs: Self) -> Self { Self(self.0 | rhs.0) }
    }
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    #[allow(non_camel_case_types)]
    pub enum uc_error {
        OK = 0, NOMEM = 1, ARCH = 2, HANDLE = 3, MODE = 4, VERSION = 5,
        READ_UNMAPPED = 6, WRITE_UNMAPPED = 7, FETCH_UNMAPPED = 8,
        HOOK = 9, INSN_INVALID = 10, MAP = 11, WRITE_PROT = 12,
        READ_PROT = 13, FETCH_PROT = 14, ARG = 15, READ_UNALIGNED = 16,
        WRITE_UNALIGNED = 17, FETCH_UNALIGNED = 18, HOOK_EXIST = 19,
        RESOURCE = 20, EXCEPTION = 21,
    }
    impl uc_error {
        pub(crate) fn from_raw(v: c_int) -> Self {
            match v {
                0 => Self::OK, 1 => Self::NOMEM, 2 => Self::ARCH,
                3 => Self::HANDLE, 4 => Self::MODE, 5 => Self::VERSION,
                6 => Self::READ_UNMAPPED, 7 => Self::WRITE_UNMAPPED,
                8 => Self::FETCH_UNMAPPED, 9 => Self::HOOK,
                10 => Self::INSN_INVALID, 11 => Self::MAP,
                12 => Self::WRITE_PROT, 13 => Self::READ_PROT,
                14 => Self::FETCH_PROT, 16 => Self::READ_UNALIGNED,
                17 => Self::WRITE_UNALIGNED, 18 => Self::FETCH_UNALIGNED,
                19 => Self::HOOK_EXIST, 20 => Self::RESOURCE,
                21 => Self::EXCEPTION, _ => Self::ARG,
            }
        }
    }
    impl fmt::Display for uc_error {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            write!(f, "unicorn error {:?}", self)
        }
    }
    impl std::error::Error for uc_error {}
    use std::os::raw::c_int;
}
use unicorn_const::{uc_error, Arch, Mode, Prot};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(non_camel_case_types)]
pub enum RegisterX86 {
    RAX = 35, RBP = 36, RCX = 38, RDI = 39, RDX = 40, RIP = 41,
    RSI = 42, RSP = 44, R8 = 91, R9 = 92, GS_BASE = 236,
}

type UcEngine = c_void;
extern "C" {
    fn uc_open(arch: c_int, mode: c_int, uc: *mut *mut UcEngine) -> c_int;
    fn uc_close(uc: *mut UcEngine) -> c_int;
    fn uc_mem_map(uc: *mut UcEngine, addr: u64, size: usize, prot: u32) -> c_int;
    fn uc_mem_protect(uc: *mut UcEngine, addr: u64, size: usize, prot: u32) -> c_int;
    fn uc_mem_write(uc: *mut UcEngine, addr: u64, bytes: *const c_void, size: usize) -> c_int;
    fn uc_mem_read(uc: *mut UcEngine, addr: u64, bytes: *mut c_void, size: usize) -> c_int;
    fn uc_reg_write(uc: *mut UcEngine, reg: c_int, value: *const c_void) -> c_int;
    fn uc_reg_read(uc: *mut UcEngine, reg: c_int, value: *mut c_void) -> c_int;
    fn uc_emu_start(uc: *mut UcEngine, begin: u64, until: u64, timeout: u64, count: usize) -> c_int;
    fn uc_emu_stop(uc: *mut UcEngine) -> c_int;
    fn uc_hook_add(uc: *mut UcEngine, hook: *mut usize, kind: c_int,
                   callback: *const c_void, user_data: *mut c_void,
                   begin: u64, end: u64) -> c_int;
    fn uc_strerror(code: c_int) -> *const c_char;
}
fn check(code: c_int) -> Result<(), uc_error> {
    if code == 0 { Ok(()) } else { Err(uc_error::from_raw(code)) }
}
pub fn strerror(code: uc_error) -> String {
    unsafe {
        let p = uc_strerror(code as c_int);
        if p.is_null() { return format!("{:?}", code); }
        std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned()
    }
}

struct HookState<D> {
    data: *mut D,
    callback: Box<dyn FnMut(&mut Unicorn<D>, u64, u32)>,
}

pub struct Unicorn<'a, D> {
    uc: *mut UcEngine,
    data: Box<D>,
    hooks: Vec<Box<HookState<D>>>,
    owns_engine: bool,
    _marker: PhantomData<&'a ()>,
}

extern "C" fn code_hook_trampoline<D>(
    uc: *mut UcEngine, address: u64, size: u32, user_data: *mut c_void,
) {
    let state = unsafe { &mut *(user_data as *mut HookState<D>) };
    // Rebuild a non-owning view over the same engine + data so the
    // closure can call mem/reg/emu_stop exactly like unicorn-engine.
    let mut view = std::mem::ManuallyDrop::new(Unicorn {
        uc,
        data: unsafe { Box::from_raw(state.data) },
        hooks: Vec::new(),
        owns_engine: false,
        _marker: PhantomData,
    });
    (state.callback)(&mut view, address, size);
}

impl<'a, D> Unicorn<'a, D> {
    pub fn new_with_data(_arch: Arch, _mode: Mode, data: D) -> Result<Self, uc_error> {
        let mut uc: *mut UcEngine = std::ptr::null_mut();
        // UC_ARCH_X86 = 4, UC_MODE_64 = 1 << 3
        check(unsafe { uc_open(4, 1 << 3, &mut uc) })?;
        Ok(Self { uc, data: Box::new(data), hooks: Vec::new(),
                  owns_engine: true, _marker: PhantomData })
    }
    pub fn get_data(&self) -> &D { &self.data }
    pub fn get_data_mut(&mut self) -> &mut D { &mut self.data }
    pub fn mem_map(&mut self, addr: u64, size: u64, prot: Prot) -> Result<(), uc_error> {
        check(unsafe { uc_mem_map(self.uc, addr, size as usize, prot.0) })
    }
    pub fn mem_protect(&mut self, addr: u64, size: u64, prot: Prot) -> Result<(), uc_error> {
        check(unsafe { uc_mem_protect(self.uc, addr, size as usize, prot.0) })
    }
    pub fn mem_write(&mut self, addr: u64, bytes: &[u8]) -> Result<(), uc_error> {
        check(unsafe { uc_mem_write(self.uc, addr, bytes.as_ptr() as *const c_void, bytes.len()) })
    }
    pub fn mem_read(&self, addr: u64, bytes: &mut [u8]) -> Result<(), uc_error> {
        check(unsafe { uc_mem_read(self.uc, addr, bytes.as_mut_ptr() as *mut c_void, bytes.len()) })
    }
    pub fn mem_read_as_vec(&self, addr: u64, size: usize) -> Result<Vec<u8>, uc_error> {
        let mut v = vec![0u8; size];
        self.mem_read(addr, &mut v)?;
        Ok(v)
    }
    pub fn reg_write(&mut self, reg: RegisterX86, value: u64) -> Result<(), uc_error> {
        check(unsafe { uc_reg_write(self.uc, reg as c_int, &value as *const u64 as *const c_void) })
    }
    pub fn reg_read(&self, reg: RegisterX86) -> Result<u64, uc_error> {
        let mut value: u64 = 0;
        check(unsafe { uc_reg_read(self.uc, reg as c_int, &mut value as *mut u64 as *mut c_void) })?;
        Ok(value)
    }
    pub fn add_code_hook<F>(&mut self, begin: u64, end: u64, callback: F) -> Result<usize, uc_error>
    where F: FnMut(&mut Unicorn<D>, u64, u32) + 'static {
        let state = Box::new(HookState {
            data: &mut *self.data as *mut D,
            callback: Box::new(callback),
        });
        let mut hook: usize = 0;
        // UC_HOOK_CODE = 1 << 2
        check(unsafe {
            uc_hook_add(self.uc, &mut hook, 1 << 2,
                        code_hook_trampoline::<D> as *const c_void,
                        &*state as *const HookState<D> as *mut c_void,
                        begin, end)
        })?;
        self.hooks.push(state);
        Ok(hook)
    }
    pub fn emu_start(&mut self, begin: u64, until: u64, timeout: u64, count: usize) -> Result<(), uc_error> {
        check(unsafe { uc_emu_start(self.uc, begin, until, timeout, count) })
    }
    pub fn emu_stop(&mut self) -> Result<(), uc_error> {
        check(unsafe { uc_emu_stop(self.uc) })
    }
}
impl<'a, D> Drop for Unicorn<'a, D> {
    fn drop(&mut self) {
        if self.owns_engine && !self.uc.is_null() {
            unsafe { uc_close(self.uc) };
        }
    }
}
