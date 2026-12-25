/*
 *  main_ppc.cpp - Startup, shutdown and address space of the PowerPC core on iOS and macOS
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

#include <errno.h>
#include <sys/mman.h>
#include <mach/vm_map.h>

#include <vector>

#include "adb.h"
#include "cpu_emulation.h"
#include "emul_op.h"
#include "ether.h"
#include "macos_util.h"
#include "main.h"
#include "prefs.h"
#include "rom_patches.h"
#include "sigsegv.h"
#include "sys.h"
#include "thunks.h"
#include "timer.h"
#include "user_strings.h"
#include "video.h"
#include "xlowmem.h"
#include "xpram.h"
#include "B2EmulatorCore.h"


/*
 *  Address space of the Mac:
 *
 *    0x00000000  Low memory
 *    0x10000000  RAM
 *    0x40800000  ROM
 *    0x5fffe000  Kernel Data (second address of the same memory)
 *    0x60000000  SheepMem
 *    0x68ffe000  Kernel Data
 *    0x80000000  Frame buffer
 *
 *  All 4 GB are reserved at once, but only pages that are used take up memory.
 */

static const size_t MAC_ADDRESS_SPACE = 0x100000000;
static const size_t GUARD_SIZE = 0x10000;			// For accesses that start just below 4 GB
static const uint32 RAM_BASE = 0x10000000;
static const uint32 ROM_BASE = 0x40800000;			// vm_ignore_write() knows this address, too
static const uint32 SHEEP_MEM_BASE = 0x60000000;
static const uint32 SIG_STACK_SIZE = 0x10000;		// Behind SheepMem
static const uint32 MIN_RAM_SIZE = 8 * 1024 * 1024;
static const uint32 MAX_RAM_SIZE = 512 * 1024 * 1024;

uint8 *VMHostBase = NULL;
bool vm_rom_protected = false;						// Mac OS must not change the patched ROM
uint32 vm_rom_writes_ignored = 0;

// Global variables of the core
void *TOC = NULL;
void *R13 = NULL;
uint32 KernelDataAddr;
uint32 BootGlobsAddr;
uint32 PVR = 0x00040000;							// PowerPC 604
int64 CPUClockSpeed = 100000000;
int64 BusClockSpeed = 100000000;
int64 TimebaseSpeed = 25000000;
uint32 RAMBase;
uint32 RAMSize;
uint32 ROMBase;
uint8 *RAMBaseHost;
uint8 *ROMBaseHost;
int boot_generation = 0;
volatile bool stop_req = false;
bool mac_has_started = false;		// Set by the first interrupt that Mac OS handles

uint32 SheepMem::page_size;
uintptr SheepMem::zero_page;
uintptr SheepMem::base = SHEEP_MEM_BASE;
uintptr SheepMem::data;
uintptr SheepMem::proc;
static uint32 sig_stack_top;

extern void init_emul_ppc(void);
extern void emul_ppc(uint32 start);
extern void exit_emul_ppc(void);

// The app may use the keyboard, the mouse and the tick at any time, also while the core stops
static pthread_mutex_t running_lock = PTHREAD_MUTEX_INITIALIZER;
static bool running = false;


/*
 *  Memory
 */

static bool map_address_space(void)
{
	const int flags = MAP_ANON | MAP_PRIVATE | MAP_NORESERVE | (VMHostBase ? MAP_FIXED : 0);
	void *base = mmap(VMHostBase, MAC_ADDRESS_SPACE + GUARD_SIZE, PROT_READ | PROT_WRITE, flags, -1, 0);
	if (base == MAP_FAILED)
		return false;
	VMHostBase = (uint8 *)base;
	return true;
}

// Let the second address of Kernel Data refer to the same memory. The pages of the host may be larger
// than Kernel Data, so what surrounds it is shared as well; Mac OS uses nothing there.
static bool map_kernel_data_alias(void)
{
	const vm_address_t page_mask = getpagesize() - 1;
	const vm_address_t source = (vm_address_t)(VMHostBase + KERNEL_DATA_BASE) & ~page_mask;
	vm_address_t target = (vm_address_t)(VMHostBase + KERNEL_DATA2_BASE) & ~page_mask;
	const vm_size_t size = (KERNEL_AREA_SIZE + page_mask) & ~page_mask;
	vm_prot_t current, maximum;
	return vm_remap(mach_task_self(), &target, size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
	                mach_task_self(), source, FALSE, &current, &maximum, VM_INHERIT_NONE) == KERN_SUCCESS;
}

bool SheepMem::Init(void)
{
	page_size = getpagesize();
	proc = base;
	zero_page = base + size / 2;
	data = base + size;
	sig_stack_top = (uint32)(base + size + SIG_STACK_SIZE);
	return true;
}

void SheepMem::Exit(void)
{
}

uintptr SignalStackBase(void)
{
	return sig_stack_top;
}

void MakeExecutable(int dummy, uint32 start, uint32 length)
{
	if (start >= ROMBase && start < ROMBase + ROM_SIZE)
		return;
	FlushCodeCache(start, start + length);
}


/*
 *  Start and stop
 */

static bool load_rom(void)
{
	const char *path = PrefsFindString("romppc");
	const int fd = path ? open(path, O_RDONLY) : -1;
	if (fd < 0) {
		ErrorAlert(GetString(STR_NO_ROM_FILE_ERR));
		return false;
	}
	std::vector<uint8> rom(ROM_SIZE);
	const ssize_t size = read(fd, rom.data(), rom.size());
	close(fd);
	if (size <= 0) {
		ErrorAlert(GetString(STR_ROM_FILE_READ_ERR));
		return false;
	}
	if (!DecodeROM(rom.data(), (uint32)size)) {
		ErrorAlert(GetString(size == ROM_SIZE ? STR_UNSUPPORTED_ROM_TYPE_ERR : STR_ROM_SIZE_ERR));
		return false;
	}
	return true;
}

static void core_load(const char *fileSharingPath)
{
	// Reserve the address space early, before other memory leaves no gap of 4 GB
	if (VMHostBase == NULL)
		map_address_space();

	int argc = 0;
	char **argv = NULL;
	PrefsInit(fileSharingPath, argc, argv);
	SysInit();
}

static void core_unload(void)
{
	SysExit();
	PrefsExit();
}

static bool init_core(void)
{
	if (!map_address_space() || !map_kernel_data_alias()) {
		ErrorAlert("Cannot reserve the address space of the Power Mac. Please quit and open the app again.");
		return false;
	}

	RAMSize = PrefsFindInt32("ramsize") & 0xfff00000;	// Round down to 1MB boundary
	if (RAMSize < MIN_RAM_SIZE) {
		WarningAlert(GetString(STR_SMALL_RAM_WARN));
		RAMSize = MIN_RAM_SIZE;
	}
	if (RAMSize > MAX_RAM_SIZE)
		RAMSize = MAX_RAM_SIZE;
	RAMBase = RAM_BASE;
	RAMBaseHost = Mac2HostAddr(RAMBase);
	ROMBase = ROM_BASE;
	ROMBaseHost = Mac2HostAddr(ROMBase);
	KernelDataAddr = KERNEL_DATA_BASE;

	// Forget everything that refers to the memory of the previous start
	boot_generation++;
	InterruptFlags = 0;
	EtherForgetMacState();
	SheepMem::Init();

	return load_rom();
}

static bool core_start(void)
{
	mac_has_started = false;
	if (!init_core()) {
		core_unload();
		return false;
	}
	if (!InitAll(NULL)) {
		ExitAll();
		core_unload();
		return false;
	}
	vm_rom_writes_ignored = 0;
	vm_rom_protected = true;
	init_emul_ppc();

	pthread_mutex_lock(&running_lock);
	running = true;
	pthread_mutex_unlock(&running_lock);
	return true;
}

static void core_run(void)
{
	emul_ppc(ROMBase + 0x310000);
}

static void core_stop(void)
{
	pthread_mutex_lock(&running_lock);
	running = false;
	pthread_mutex_unlock(&running_lock);

	ExitAll();			// Ends the threads that trigger interrupts, so the CPU must go last
	exit_emul_ppc();
	vm_rom_protected = false;
	stop_req = false;
	core_unload();

	map_address_space();	// Gives the used memory back, but keeps the reservation
}

static void core_request_stop(void)
{
	pthread_mutex_lock(&running_lock);
	if (running) {
		stop_req = true;
		TriggerInterrupt();
	}
	pthread_mutex_unlock(&running_lock);
}

static void core_clear_stop_request(void)
{
	stop_req = false;
}

// Mac OS was shut down
void QuitEmulator(void)
{
	stop_req = true;
	TriggerInterrupt();
	B2MacDidShutDown();
}


/*
 *  60 Hz tick
 */

static void core_tick(bool second_elapsed)
{
	pthread_mutex_lock(&running_lock);
	if (running) {
		if (second_elapsed)
			WriteMacInt32(0x20c, TimerDateTime());
		if (stop_req || ReadMacInt32(XLM_IRQ_NEST) == 0) {
			SetInterruptFlag(INTFLAG_VIA);
			TriggerInterrupt();
		}
	}
	pthread_mutex_unlock(&running_lock);
}


/*
 *  Interrupts
 */

volatile uint32 InterruptFlags = 0;

void SetInterruptFlag(uint32 flag)
{
	__atomic_or_fetch(&InterruptFlags, flag, __ATOMIC_SEQ_CST);
}

void ClearInterruptFlag(uint32 flag)
{
	__atomic_and_fetch(&InterruptFlags, ~flag, __ATOMIC_SEQ_CST);
}

void DisableInterrupt(void)
{
	WriteMacInt32(XLM_IRQ_NEST, ReadMacInt32(XLM_IRQ_NEST) + 1);
}

void EnableInterrupt(void)
{
	WriteMacInt32(XLM_IRQ_NEST, ReadMacInt32(XLM_IRQ_NEST) - 1);
}


/*
 *  Threads
 */

void Set_pthread_attr(pthread_attr_t *attr, int priority)
{
	pthread_attr_init(attr);
}

struct B2_mutex {
	pthread_mutex_t m;
};

B2_mutex *B2_create_mutex(void)
{
	B2_mutex *mutex = new B2_mutex;
	pthread_mutex_init(&mutex->m, NULL);
	return mutex;
}

void B2_lock_mutex(B2_mutex *mutex)
{
	pthread_mutex_lock(&mutex->m);
}

void B2_unlock_mutex(B2_mutex *mutex)
{
	pthread_mutex_unlock(&mutex->m);
}

void B2_delete_mutex(B2_mutex *mutex)
{
	pthread_mutex_destroy(&mutex->m);
	delete mutex;
}


/*
 *  Alerts and debugging
 */

void ErrorAlert(const char *text)
{
	B2ShowCoreAlert(GetString(STR_ERROR_ALERT_TITLE), text);
}

void WarningAlert(const char *text)
{
	B2ShowCoreAlert(GetString(STR_WARNING_ALERT_TITLE), text);
}

bool ChoiceAlert(const char *text, const char *pos, const char *neg)
{
	return false;
}

void Dump68kRegs(M68kRegisters *r)
{
}

// No signal handler is installed: the whole address space is accessible and vm.hpp protects the ROM
sigsegv_address_t sigsegv_get_fault_address(sigsegv_info_t *sip)
{
	return 0;
}

sigsegv_address_t sigsegv_get_fault_instruction_address(sigsegv_info_t *sip)
{
	return 0;
}


/*
 *  Interface for the app
 */

template <void (*function)(int)> static void while_running(int argument)
{
	pthread_mutex_lock(&running_lock);
	if (running)
		function(argument);
	pthread_mutex_unlock(&running_lock);
}

static void core_mouse_moved(int x, int y)
{
	pthread_mutex_lock(&running_lock);
	if (running)
		ADBMouseMoved(x, y);
	pthread_mutex_unlock(&running_lock);
}

extern void BackupXPRAM(void);

extern "C" const B2EmulatorCore B2CorePPC = {
	core_load, core_unload,
	core_start, core_run, core_stop,
	core_request_stop, core_clear_stop_request, core_tick, BackupXPRAM,
	while_running<ADBKeyDown>, while_running<ADBKeyUp>,
	while_running<ADBMouseDown>, while_running<ADBMouseUp>,
	core_mouse_moved, ADBSetRelMouseMode
};
