#pragma once

namespace tiger_native {

// Registers tiger_native_translator / tiger_native_processor / tiger_dispatch.
// Safe to call once per process; the two loading paths (frontend bundle
// discovery and user-directory loadlib) both funnel through here.
void register_components();

} // namespace tiger_native
