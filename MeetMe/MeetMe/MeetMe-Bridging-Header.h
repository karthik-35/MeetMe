//
//  MeetMe-Bridging-Header.h
//
//  whisper.cpp's public API (`whisper.h`) is a plain C header — no Swift Package
//  or module involved. A "bridging header" is Xcode's mechanism for handing a
//  Swift target a C/Objective-C header and having every function, struct, and
//  enum in it become directly callable from Swift, with no wrapper code needed.
//
//  This file is wired in via the "Objective-C Bridging Header" build setting
//  (SWIFT_OBJC_BRIDGING_HEADER) in project.pbxproj — Xcode reads that setting,
//  compiles this header, and makes everything below available to every .swift
//  file in the target automatically (no `import` statement required).
//
//  whisper.h itself lives in ThirdParty/whisper/generated/include/, which is added to
//  HEADER_SEARCH_PATHS so the #include below can find it.
//

#include "whisper.h"
