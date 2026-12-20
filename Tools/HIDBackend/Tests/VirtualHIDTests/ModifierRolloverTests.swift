import Testing
import VirtualHID

/// F-030: modifier rollover must retain a still-held key across reports.
struct ModifierRolloverTests {
    @Test func heldVSurvivesControlReleaseWithoutAnIntermediateKeyUp() {
        var previous = WMBHIDState()
        previous.modifiers = 1 // Ctrl
        previous.key_count = 2; previous.keys.0 = 0x19; previous.keys.1 = 0x06 // V and C
        previous.consumer_count = 1; previous.consumer_keys.0 = 0x6f
        previous.top_case_count = 1; previous.top_case_keys.0 = 8
        previous.vendor_count = 1; previous.vendor_keys.0 = 0x10
        previous.desktop_count = 1; previous.desktop_keys.0 = 0x81
        var afterControlUp = WMBHIDState()
        afterControlUp.key_count = 1; afterControlUp.keys.0 = 0x19 // V stays held; C is released
        afterControlUp.consumer_count = 1; afterControlUp.consumer_keys.0 = 0x6f
        afterControlUp.top_case_count = 1; afterControlUp.top_case_keys.0 = 8
        afterControlUp.vendor_count = 1; afterControlUp.vendor_keys.0 = 0x10
        afterControlUp.desktop_count = 1; afterControlUp.desktop_keys.0 = 0x81
        var reports = [WMBHIDState](repeating: .init(), count: 3)
        let count = wmb_plan_state_transition(&previous, &afterControlUp, &reports, reports.count)
        #expect(count == 2)
        #expect(reports[0].modifiers == 1) // Old Ctrl remains through the retirement edge.
        #expect(reports[0].key_count == 1 && reports[0].keys.0 == 0x19)
        #expect(reports[0].consumer_count == 1 && reports[0].consumer_keys.0 == 0x6f)
        #expect(reports[0].top_case_count == 1 && reports[0].top_case_keys.0 == 8)
        #expect(reports[0].vendor_count == 1 && reports[0].vendor_keys.0 == 0x10)
        #expect(reports[0].desktop_count == 1 && reports[0].desktop_keys.0 == 0x81)
        #expect(reports[1].modifiers == 0)
        #expect(reports[1].key_count == 1 && reports[1].keys.0 == 0x19)

        var afterVUp = WMBHIDState()
        let releaseCount = wmb_plan_state_transition(&afterControlUp, &afterVUp, &reports, reports.count)
        #expect(releaseCount == 1)
        #expect(reports[0].key_count == 0 && reports[0].modifiers == 0)
        #expect(reports[0].consumer_count == 0 && reports[0].top_case_count == 0)
        #expect(reports[0].vendor_count == 0 && reports[0].desktop_count == 0)
    }
}
