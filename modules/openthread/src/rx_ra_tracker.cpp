#include "border_router/rx_ra_tracker.cpp"

// The instance destructor needs these pool releases even when the compiler
// inlines every call in the translation unit that defines them.
namespace ot {
namespace BorderRouter {
template void RxRaTracker::Entry<OnLinkPrefix>::Free();
template void RxRaTracker::Entry<RoutePrefix>::Free();
template void RxRaTracker::Entry<RdnssAddress>::Free();
template void RxRaTracker::Entry<IfAddress>::Free();
} // namespace BorderRouter
} // namespace ot
