#include "lib/hdlc/hdlc.hpp"

namespace {
struct DecodeContext
{
    using Handler = void (*)(void *, otError, const uint8_t *, uint16_t);

    ot::Spinel::FrameBuffer<2048> frame;
    Handler handler;
    void *context;

    static void dispatch(void *context, otError error)
    {
        auto &self = *static_cast<DecodeContext *>(context);
        self.handler(self.context, error, self.frame.GetFrame(), self.frame.GetLength());
        self.frame.Clear();
    }
};
} // namespace

extern "C" void microzig_test_decode_hdlc(const uint8_t *bytes, uint16_t length,
                                          DecodeContext::Handler handler, void *context)
{
    DecodeContext state{{}, handler, context};
    ot::Hdlc::Decoder decoder;
    decoder.Init(state.frame, DecodeContext::dispatch, &state);
    decoder.Decode(bytes, length);
}
