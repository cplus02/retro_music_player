import CADLMIDI
import CFluidSynth
import CMT32Emu
import Testing

// S03 acceptance: vendored C libraries link and report versions.

@Test func fluidSynthVersion() {
    let v = String(cString: fluid_version_str())
    print("FluidSynth:", v)
    #expect(!v.isEmpty)
}

@Test func mt32emuVersion() {
    let v = String(cString: mt32emu_get_library_version_string())
    print("MT32Emu:", v)
    #expect(!v.isEmpty)
}

@Test func adlmidiVersion() {
    let v = String(cString: adl_linkedLibraryVersion())
    print("ADLMIDI:", v)
    #expect(!v.isEmpty)
}
