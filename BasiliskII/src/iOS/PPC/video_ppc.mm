/*
 *  video_ppc.mm - Video output of the PowerPC core on iOS and macOS
 *
 *  SheepShaver (C) 1997-2008 Christian Bauer and Marc Hellwig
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

#include "sysdeps.h"

#include <atomic>
#include <vector>

#include "cpu_emulation.h"
#include "main.h"
#include "prefs.h"
#include "video.h"
#include "video_modes_ios.h"

// Everything here runs on the emulator thread. The frame buffer is part of the address space of the
// Mac, which stays reserved, so images may refer to it even after the emulator has stopped.
static const uint32 FRAME_BUFFER_BASE = 0x80000000;

static CGColorSpaceRef color_space = NULL;
static int32 frame_skip;
static std::atomic_bool image_delivery_pending(false);

static int bits_per_pixel(uint32 apple_mode)
{
	return 1 << (apple_mode - APPLE_1_BIT);
}

static uint32 apple_id_for_size(CGSize size, uint32 &next_custom_id)
{
	if (size_matches(size, CGSizeMake(640, 480)))
		return APPLE_W_640x480;
	if (size_matches(size, CGSizeMake(1024, 768)))
		return APPLE_1024x768;
	if (size_matches(size, CGSizeMake(1280, 1024)))
		return APPLE_1280x1024;
	return next_custom_id++;
}

static void update_color_space(void)
{
	CGColorSpaceRelease(color_space);
	color_space = CGColorSpaceCreateDeviceRGB();
	if (IsDirectMode(VModes[cur_mode].viAppleMode))
		return;

	uint8 table[256 * 3];
	for (int i = 0; i < 256; i++) {
		table[i * 3] = mac_pal[i].red;
		table[i * 3 + 1] = mac_pal[i].green;
		table[i * 3 + 2] = mac_pal[i].blue;
	}
	CGColorSpaceRef rgb = color_space;
	color_space = CGColorSpaceCreateIndexed(rgb, 255, table);
	CGColorSpaceRelease(rgb);
}

static void update_image(void)
{
	bool expected = false;
	if (!image_delivery_pending.compare_exchange_strong(expected, true))
		return;

	const VideoInfo &mode = VModes[cur_mode];
	const int bpp = bits_per_pixel(mode.viAppleMode);
	CGBitmapInfo info = (CGBitmapInfo)kCGImageAlphaNone;
	int bpc = bpp;
	if (mode.viAppleMode == APPLE_16_BIT) {
		info = kCGBitmapByteOrder16Big | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
		bpc = 5;
	} else if (mode.viAppleMode == APPLE_32_BIT) {
		info = kCGBitmapByteOrder32Big | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
		bpc = 8;
	}

	CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, Mac2HostAddr(screen_base), (size_t)mode.viRowBytes * mode.viYsize, NULL);
	CGImageRef image = CGImageCreate(mode.viXsize, mode.viYsize, bpc, bpp, mode.viRowBytes, color_space, info, provider, NULL, false, kCGRenderingIntentDefault);
	CGDataProviderRelease(provider);
	if (image == NULL) {
		image_delivery_pending = false;
		return;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		[sharedScreenView updateImage:image];
		CGImageRelease(image);
		image_delivery_pending = false;
	});
}

static void set_mode(int index)
{
	cur_mode = index;
	screen_base = FRAME_BUFFER_BASE;
	update_color_space();
	sharedScreenView.screenSize = CGSizeMake(VModes[index].viXsize, VModes[index].viYsize);
	update_image();
}


/*
 *  Initialization
 */

bool VideoInit(void)
{
	// The driver data of the previous start pointed into memory that is gone
	delete private_data;
	private_data = NULL;

	frame_skip = PrefsFindInt32("frameskip");
	[sharedScreenView reloadVideoModes];

	const CGSize selected_size = configured_video_size();
	const uint32 selected_mode = DepthModeForPixelDepth(configured_video_depth());
	uint32 next_custom_id = APPLE_CUSTOM;
	int count = 0;
	int selected_index = 0;
	for (CGSize size : mac_visible_video_mode_sizes(selected_size)) {
		const uint32 apple_id = apple_id_for_size(size, next_custom_id);
		for (uint32 mode = APPLE_1_BIT; mode <= APPLE_32_BIT; mode++) {
			VideoInfo &info = VModes[count];
			info.viType = DIS_WINDOW;
			info.viXsize = (uint16)size.width;
			info.viYsize = (uint16)size.height;
			info.viRowBytes = ((info.viXsize * bits_per_pixel(mode) + 127) / 128) * 16;	// Multiple of 16 bytes
			info.viAppleMode = mode;
			info.viAppleID = apple_id;
			if (mode == selected_mode && size_matches(size, selected_size))
				selected_index = count;
			count++;
		}
	}
	VModes[count].viType = DIS_INVALID;

	display_type = DIS_WINDOW;
	save_conf_id = VModes[selected_index].viAppleID;
	save_conf_mode = VModes[selected_index].viAppleMode;
	for (int i = 0; i < 256; i++)
		mac_pal[i].red = mac_pal[i].green = mac_pal[i].blue = 255 - i;
	set_mode(selected_index);
	video_activated = true;
	return true;
}

void VideoExit(void)
{
	video_activated = false;
	CGColorSpaceRelease(color_space);
	color_space = NULL;
}


/*
 *  Called 60 times a second
 */

void VideoVBL(void)
{
	static int tick_counter = 0;
	if (++tick_counter >= frame_skip) {
		tick_counter = 0;
		update_image();
	}

	if (private_data != NULL && private_data->interruptsEnabled)
		VSLDoInterruptService(private_data->vslServiceID);
}


/*
 *  Called by the video driver
 */

// VDSwitchInfo struct and result codes; video_defs.h clashes with the headers of macOS
enum {
	csMode = 0,
	csData = 2,
	csPage = 6,
	csBaseAddr = 8
};
static const int16 MAC_NO_ERR = 0;
static const int16 MAC_PARAM_ERR = -50;

int16 video_mode_change(VidLocals *csSave, uint32 ParamPtr)
{
	const uint32 mode = ReadMacInt16(ParamPtr + csMode);
	const uint32 apple_id = ReadMacInt32(ParamPtr + csData);
	for (int i = 0; VModes[i].viType != DIS_INVALID; i++) {
		if (VModes[i].viAppleMode != mode || VModes[i].viAppleID != apple_id)
			continue;
		csSave->saveMode = mode;
		csSave->saveData = apple_id;
		csSave->savePage = ReadMacInt16(ParamPtr + csPage);
		if (i != cur_mode)
			set_mode(i);
		csSave->saveBaseAddr = screen_base;
		WriteMacInt32(ParamPtr + csBaseAddr, screen_base);
		return MAC_NO_ERR;
	}
	return MAC_PARAM_ERR;
}

void video_set_palette(void)
{
	update_color_space();
	update_image();
}

// The Mac draws its cursor itself
bool video_can_change_cursor(void)
{
	return false;
}

void video_set_cursor(void)
{
}

void video_set_dirty_area(int x, int y, int w, int h)
{
}

void VideoQuitFullScreen(void)
{
}
