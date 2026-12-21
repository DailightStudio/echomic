import 'package:flutter/material.dart';

// Brand accents shared by the theme and the screens ("stage + neon").
const Color kNeonA = Color(0xFF9B5CFF); // violet: start gradient start, sliders
const Color kNeonB = Color(0xFFFF4FA3); // pink: start gradient end, meter glow
const Color kRec = Color(0xFFFF3B5C); // record
const Color kTune = Color(0xFF2EE6D6); // auto-tune pad
const Color kStageBg = Color(0xFF0E0B14);
const Color kPremium =
    Color(0xFFFFC857); // gold: crowns, premium pills, trial badge
const Color kPremiumOn = Color(0xFF2A1E00); // text/icons on a gold fill
const Color kLive = kRec; // "mic is live" pill

// 1.0.9 mockup refresh tokens.
const Color kPanel = Color(0xFF211E2A);
const Color kPanelBorder = Color(0x0FFFFFFF); // white 6%
const Color kChipFill = Color(0xFF262231);
const Color kChipSelected = Color(0xFF442868);
// Inactive tracks and meter segments are two colours because no single colour is 3:1 against
// both the dark backgrounds and the neon fills (the fills are only ~4:1 from the background):
// the body is >= 3:1 against every fill (kNeonA, kNeonB, lavender, kTune, kLockedFill) and the
// outline around it (also the unplayed waveform bars) is >= 3:1 against kPanel, kStageBg, the
// deck and the sheet, and against the body.
const Color kTrackOff = Color(0xFF2A2440);
const Color kTrackEdge = Color(0xFF7A7399);
const Color kLockedFill =
    Color(0xFF8E5FE8); // locked slider fill; >= 3:1 against kTrackOff
const Color kPremiumTint = Color(0xFF31261F);
const List<Color> kPremiumGradient = [Color(0xFFFFDA88), Color(0xFFFFBF59)];
const List<Color> kNeonGradient = [kNeonA, kNeonB];
const Color kFastFill = Color(0xFF163633);
const Color kSlowFill = Color(0xFF392822);
const Color kNeutralLine = Color(0xFF7B6EA6); // >= 3:1 on kPanel
const Color kMrPlayDisabled =
    Color(0x80E6D6FF); // MR play button, disabled; >= 3:1 on kPanel
const Color kWatchFill = Color(0xFF322A44);
const List<Color> kCoverGradient = [Color(0xFFD879B9), Color(0xFF582B94)];
const double kRadiusPanel = 24;
const double kRadiusButton = 16;
const double kRadiusSheet = 28;
