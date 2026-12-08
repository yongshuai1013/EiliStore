// EiliStore 橋接標頭：把 RustLogin 靜態庫（isideload 登入）的 C 接口帶進 Swift。
// 標頭由 Scripts/build-rust-login.sh  staged 到 build/rust-login-out/include。
#include "apparition_anisette.h"
// RustPair 靜態庫（App 內生成配對紀錄）的 C 接口；
// 標頭由 Scripts/build-rust-pair.sh staged 到 build/rust-pair-out/include。
#include "rust_pair.h"
