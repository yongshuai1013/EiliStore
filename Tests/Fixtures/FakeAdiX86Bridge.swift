import Foundation

// Test double for the Rust x86 ADI bridge (RustLogin/include/apparition_anisette.h).
// The offline harness has no Rust static library, so macOS/Windows fetches
// return the same honest error JSON shape the real bridge uses.
func eili_adi_x86_headers(_ requestJSON: String) -> UnsafeMutablePointer<CChar>? {
    strdup("{\"error\":\"x86 ADI bridge unavailable in offline tests\"}")
}

func eili_adi_x86_free(_ ptr: UnsafeMutablePointer<CChar>) {
    free(ptr)
}

func eili_adi_extract_windows(_ requestJSON: String) -> UnsafeMutablePointer<CChar>? {
    strdup("{\"error\":\"x86 ADI bridge unavailable in offline tests\"}")
}
