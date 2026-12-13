/* S03: compilation unit for the header-only CFluidSynth wrapper.
 * The real API comes from the S01 xcframework via shim.h; SwiftPM needs
 * at least one source file per C target to produce an object file. */
typedef int CFluidSynth_anchor;
