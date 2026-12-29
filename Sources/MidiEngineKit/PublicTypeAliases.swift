// SPDX-License-Identifier: GPL-3.0-or-later
// Single-door re-exports for the frontend: the app-facing vocabulary that
// lives in the lower modules, surfaced here as typealiases so the app
// imports this module only. Only types the frontend actually uses belong
// in this file.

import MidiCompat
import MidiEngineCore
import MidiSequencer

public typealias MIDIStandard = MidiEngineCore.MIDIStandard
public typealias SongPosition = MidiEngineCore.SongPosition
public typealias Diagnostic = MidiEngineCore.Diagnostic
public typealias EngineError = MidiEngineCore.EngineError
public typealias SongContainer = MidiEngineCore.SongContainer
public typealias EncodingDetector = MidiEngineCore.EncodingDetector
public typealias PreScanner = MidiEngineCore.PreScanner

public typealias DisplaySource = MidiCompat.DisplaySource
public typealias DotMatrix16 = MidiCompat.DotMatrix16
public typealias HardwareDisplayEvent = MidiCompat.HardwareDisplayEvent
public typealias PresetFallbackInfo = MidiCompat.PresetFallbackInfo

public typealias GMFamily = MidiSequencer.GMFamily
public typealias LoopMode = MidiSequencer.LoopMode
public typealias LoopRange = MidiSequencer.LoopRange
public typealias ScoreClef = MidiSequencer.ScoreClef
public typealias ScoreNoteSpan = MidiSequencer.ScoreNoteSpan
public typealias ScorePart = MidiSequencer.ScorePart

public typealias BackendNameKey = MidiEngineCore.BackendNameKey
public typealias EngineMessage = MidiEngineCore.EngineMessage
public typealias FluidSynthOptions = MidiEngineCore.FluidSynthOptions
public typealias FluidSynthQuality = MidiEngineCore.FluidSynthQuality
