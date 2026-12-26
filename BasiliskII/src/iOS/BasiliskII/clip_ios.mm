/*
 *  clip_ios.mm - Clipboard handling, exchanges text with iOS and macOS
 *
 *  Basilisk II (C) 1997-2008 Christian Bauer
 *
 *  This program is free software; you can redistribute it and/or modify
 *  it under the terms of the GNU General Public License as published by
 *  the Free Software Foundation; either version 2 of the License, or
 *  (at your option) any later version.
 *
 *  This program is distributed in the hope that it will be useful,
 *  but WITHOUT ANY WARRANTY; without even the implied warranty of
 *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *  GNU General Public License for more details.
 *
 *  You should have received a copy of the GNU General Public License
 *  along with this program; if not, write to the Free Software
 *  Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
 */

#import <TargetConditionals.h>
#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
typedef NSPasteboard HostPasteboard;
#else
#import <MobileCoreServices/MobileCoreServices.h>
typedef UIPasteboard HostPasteboard;
#endif

#include "sysdeps.h"

#include "clip.h"
#include "cpu_emulation.h"
#include "main.h"
#include "emul_op.h"
#include "rom_patches.h"

#undef DEBUG
#define DEBUG 0
#include "debug.h"

/*
 *  Text gets into the emulated Mac when a program there asks for it, and not each time it changes: reading
 *  the host pasteboard may trigger a notice of the system.
 *
 *  Each Mac program has a scrap of its own while it is running, and TextEdit has another one that most
 *  programs only fill from the scrap when they become active. So both are updated, for each program.
 */

// Low memory globals
const uint32 lowMBState = 0x172;
const uint32 lowKeyMap = 0x174;
const uint32 lowCurrentA5 = 0x904;
const uint32 lowMenuList = 0xa1c;
const uint32 lowTheMenu = 0xa26;
const uint32 lowTEScrpLength = 0xab0;
const uint32 lowTEScrpHandle = 0xab4;

// Fields of a TextEdit record
const uint32 teSelStart = 0x20;
const uint32 teSelEnd = 0x22;
const uint32 teLength = 0x3c;

const uint32 MAX_TEXT_EDIT_LENGTH = 32000;

// The newest text on either side, in Mac OS Roman with Mac line endings
static NSData *text = nil;
static uint32 text_number = 0;			// changes with the text
static uint32 mac_text_number = 0;		// the text with this number is from the Mac or older than its scrap
static NSInteger host_change_count = -1;	// of the host pasteboard when it was last read or written

static bool importing = false;			// ZeroScrap() and PutScrap() are called by this file
static bool scrap_restored = false;		// a program has put a text again that it had before

// What the Mac programs have received, identified by their A5
struct mac_program {
	uint32 a5;
	uint32 scrap_number;
	uint32 text_edit_number;
};
const int MAX_PROGRAMS = 32;
static mac_program programs[MAX_PROGRAMS];
static int next_program = 0;
static uint32 active_program = 0;		// A5 of the last program that has read its scrap


/*
 *  Host pasteboard
 */

static bool HostHasString(HostPasteboard *pasteboard)
{
#if TARGET_OS_OSX
	return [pasteboard availableTypeFromArray:@[NSPasteboardTypeString]] != nil;
#else
	return pasteboard.hasStrings;
#endif
}

static NSString *HostString(HostPasteboard *pasteboard)
{
#if TARGET_OS_OSX
	return [pasteboard stringForType:NSPasteboardTypeString];
#else
	return pasteboard.string;
#endif
}

static void SetHostString(HostPasteboard *pasteboard, NSString *string)
{
#if TARGET_OS_OSX
	[pasteboard clearContents];
	[pasteboard setString:string forType:NSPasteboardTypeString];
#else
	pasteboard.string = string;
#endif
}

// Whether the system lets the app read the pasteboard without asking the user
static bool CanReadSilently(HostPasteboard *pasteboard)
{
#if TARGET_OS_OSX
	return pasteboard.accessBehavior == NSPasteboardAccessBehaviorAlwaysAllow;
#else
	return false;
#endif
}

// Gets a newer text from the host
static void ReadHostText(bool pasting)
{
	HostPasteboard *pasteboard = [HostPasteboard generalPasteboard];
	NSInteger change_count = pasteboard.changeCount;
	if (change_count == host_change_count || (!pasting && !CanReadSilently(pasteboard)))
		return;
	host_change_count = change_count;
	if (!HostHasString(pasteboard))
		return;

	// Mac OS Roman has no combining characters, but the names of files often contain them
	NSString *string = HostString(pasteboard).precomposedStringWithCanonicalMapping;
	string = [string stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\r"];
	string = [string stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
	NSData *data = [string dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
	if (data.length == 0 || data.length > RAMSize / 16)
		return;
	text = data;
	text_number++;
}

// Gives a text of the Mac to the host
static void WriteHostText(NSData *data)
{
	HostPasteboard *pasteboard = [HostPasteboard generalPasteboard];
	bool changed = ![data isEqualToData:text];
	if (changed) {
		text = data;
		text_number++;
	}
	if (changed || pasteboard.changeCount != host_change_count) {
		NSString *string = [[NSString alloc] initWithData:data encoding:NSMacOSRomanStringEncoding];
		SetHostString(pasteboard, [string stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"]);
	}
	host_change_count = pasteboard.changeCount;
	mac_text_number = text_number;
}


/*
 *  Scraps of the current Mac program
 */

static mac_program *CurrentProgram(void)
{
	uint32 a5 = ReadMacInt32(lowCurrentA5);
	for (int i=0; i<MAX_PROGRAMS; i++) {
		if (programs[i].a5 == a5)
			return &programs[i];
	}
	mac_program *program = &programs[next_program];
	next_program = (next_program + 1) % MAX_PROGRAMS;
	program->a5 = a5;
	program->scrap_number = program->text_edit_number = 0;
	return program;
}

static bool SetMacScrap(NSData *data)
{
	static const uint8 proc[] = {
		0x59, 0x8f,					// subq.l	#4,sp
		0xa9, 0xfc,					// ZeroScrap()
		0x2f, 0x3c, 0, 0, 0, 0,		// move.l	#length,-(sp)
		0x2f, 0x3c, 0, 0, 0, 0,		// move.l	#type,-(sp)
		0x2f, 0x3c, 0, 0, 0, 0,		// move.l	#outbuf,-(sp)
		0xa9, 0xfe,					// PutScrap()
		0x58, 0x8f,					// addq.l	#4,sp
		M68K_RTS >> 8, M68K_RTS & 0xff
	};
	uint32 length = (uint32)data.length;

	M68kRegisters r = {};
	r.a[5] = ReadMacInt32(lowCurrentA5);
	r.d[0] = sizeof(proc) + length;
	Execute68kTrap(0xa71e, &r);			// NewPtrSysClear()
	uint32 proc_area = r.a[0];
	if (proc_area == 0)
		return false;

	uint32 scrap_area = proc_area + sizeof(proc);
	Host2Mac_memcpy(proc_area, proc, sizeof(proc));
	Host2Mac_memcpy(scrap_area, data.bytes, length);
	WriteMacInt32(proc_area + 6, length);
	WriteMacInt32(proc_area + 12, 'TEXT');
	WriteMacInt32(proc_area + 18, scrap_area);
	importing = true;
	Execute68k(proc_area, &r);
	importing = false;

	r.a[0] = proc_area;
	Execute68kTrap(0xa01f, &r);			// DisposePtr()
	return true;
}

// Returns false if the text was cut off because the TextEdit record has not enough room for it
static bool SetTextEditScrap(NSData *data, uint32 te_handle)
{
	uint32 scrap_handle = ReadMacInt32(lowTEScrpHandle);
	uint32 te = te_handle ? ReadMacInt32(te_handle) : 0;
	if (scrap_handle == 0 || te == 0)
		return true;

	// Programs check the length before they paste, but that was the length of the old text
	uint32 used = ReadMacInt16(te + teLength) - (ReadMacInt16(te + teSelEnd) - ReadMacInt16(te + teSelStart));
	uint32 room = used < MAX_TEXT_EDIT_LENGTH ? MAX_TEXT_EDIT_LENGTH - used : 0;
	uint32 length = MIN((uint32)data.length, room);

	M68kRegisters r = {};
	r.a[5] = ReadMacInt32(lowCurrentA5);
	r.a[0] = scrap_handle;
	r.d[0] = length;
	Execute68kTrap(0xa024, &r);			// SetHandleSize()
	if ((r.d[0] & 0xffff) == 0) {
		Host2Mac_memcpy(ReadMacInt32(scrap_handle), data.bytes, length);
		WriteMacInt16(lowTEScrpLength, length);
	}
	return length == data.length;
}

static NSData *TextEditScrap(void)
{
	uint32 scrap_handle = ReadMacInt32(lowTEScrpHandle);
	uint32 scrap = scrap_handle ? ReadMacInt32(scrap_handle) : 0;
	uint32 length = ReadMacInt16(lowTEScrpLength);
	return scrap && length ? [NSData dataWithBytes:Mac2HostAddr(scrap) length:length] : nil;
}

static void ImportText(mac_program *program, bool pasting)
{
	ReadHostText(pasting);
	if (text_number != mac_text_number && text_number != program->scrap_number && SetMacScrap(text))
		program->scrap_number = text_number;
}

// The title of the Edit menu, the third one, is highlighted while a program executes one of its commands
static bool InEditCommand(void)
{
	uint16 menu_id = ReadMacInt16(lowTheMenu);
	uint32 list_handle = ReadMacInt32(lowMenuList);
	if (menu_id == 0 || list_handle == 0)
		return false;
	uint32 list = ReadMacInt32(list_handle);
	if (list == 0 || ReadMacInt16(list) < 18)	// offset of the last menu
		return false;
	uint32 menu_handle = ReadMacInt32(list + 18);
	uint32 menu = menu_handle ? ReadMacInt32(menu_handle) : 0;
	return menu != 0 && ReadMacInt16(menu) == menu_id;
}


// Some programs read their scrap all the time, for example to enable the command in the menu
static bool CommandPossible(void)
{
	bool mouse_down = (ReadMacInt8(lowMBState) & 0x80) == 0;
	bool command_key_down = (ReadMacInt8(lowKeyMap + 6) & 0x80) != 0;
	return mouse_down || command_key_down || InEditCommand();
}

// When they become inactive or quit, programs put the text of TextEdit again, even if it is an old one
static bool IsOldText(NSData *data)
{
	bool host_is_newer = text_number != mac_text_number || [HostPasteboard generalPasteboard].changeCount != host_change_count;
	return host_is_newer && !InEditCommand() && ([data isEqualToData:text] || [data isEqualToData:TextEditScrap()]);
}


/*
 *  Initialization
 */

void ClipInit(void)
{
	text = nil;
	text_number = mac_text_number = 0;
	host_change_count = -1;
	importing = scrap_restored = false;
	memset(programs, 0, sizeof(programs));
	next_program = 0;
	active_program = 0;
}


/*
 *  Deinitialization
 */

void ClipExit(void)
{
	text = nil;
}


/*
 *  Mac application reads clipboard
 */

void GetScrap(void **handle, uint32 type, int32 offset)
{
	@autoreleasepool {
		mac_program *program = CurrentProgram();
		bool activated = program->a5 != active_program;	// Some programs only read it then
		active_program = program->a5;
		// For all types: the ones that are older than the text of the host must be gone
		ImportText(program, activated || CommandPossible());
	}
}


/*
 *  ZeroScrap() is called before a Mac application writes to the clipboard; clears out the previous contents
 */

void ZeroScrap()
{
	if (!importing)
		scrap_restored = false;
}


/*
 *  Mac application wrote to clipboard
 */

void PutScrap(uint32 type, void *scrap, int32 length)
{
	if (importing || length <= 0)
		return;

	@autoreleasepool {
		if (type == 'TEXT') {
			NSData *data = [NSData dataWithBytes:scrap length:length];
			scrap_restored = IsOldText(data);
			if (scrap_restored) {
				// It has replaced the text of the host
				for (mac_program &program : programs)
					program.scrap_number = 0;
			} else {
				WriteHostText(data);
			}
		} else if (!scrap_restored) {
			// Pictures and other types stay in the Mac, but they are newer than the text of the host
			host_change_count = [HostPasteboard generalPasteboard].changeCount;
			mac_text_number = text_number;
		}
	}
}


/*
 *  Mac application pastes with TextEdit
 */

void TextEditPaste(uint32 te_handle)
{
	@autoreleasepool {
		mac_program *program = CurrentProgram();
		ImportText(program, true);
		if (text_number != mac_text_number && text_number != program->text_edit_number && SetTextEditScrap(text, te_handle))
			program->text_edit_number = text_number;
	}
}


/*
 *  Mac application has cut or copied with TextEdit; it may not write the text to the clipboard before it becomes inactive
 */

void TextEditCopied(void)
{
	@autoreleasepool {
		NSData *data = TextEditScrap();
		if (data)
			WriteHostText(data);
	}
}
