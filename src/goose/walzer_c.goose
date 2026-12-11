// What walzer.goose needs from the song core's C ABI (tune_api.zig) that is
// not itself public API. Goose has no privacy, so these are in a namespace
// of their own to keep `tune::` to the API. Do not call them from a game.
namespace walzer_c;

extern fn error_copy(handle: u64, out: u8[:]) -> i64 = "tune_goose_error_copy";
extern fn set_error(handle: u64, text: const u8[:]) = "tune_goose_set_error";
extern fn bank_error_copy(out: u8[:]) -> i64 = "tune_goose_bank_error_copy";
extern fn bank_set_error(text: const u8[:]) = "tune_goose_bank_set_error";
