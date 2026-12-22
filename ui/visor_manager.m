// Native macOS AppKit VM Library & Creator/Editor window for Visor.
// Launched via `bin/visor-ui --manager <library_dir>` by `vmm/manager.xo`.
// Speaks newline-delimited JSON over stdin (ManagerResp) and stdout (ManagerReq).

#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *json_str(NSDictionary *d, NSString *key, NSString *fallback) {
  id v = d[key];
  if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
  return fallback;
}

static NSInteger json_int(NSDictionary *d, NSString *key, NSInteger fallback) {
  id v = d[key];
  if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v integerValue];
  if ([v isKindOfClass:[NSString class]]) return [(NSString *)v integerValue];
  return fallback;
}

static BOOL json_bool(NSDictionary *d, NSString *key, BOOL fallback) {
  id v = d[key];
  if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v boolValue];
  return fallback;
}

static NSArray<NSString *> *json_str_list(NSDictionary *d, NSString *key) {
  id v = d[key];
  if (![v isKindOfClass:[NSArray class]]) return @[];
  NSMutableArray<NSString *> *out = [NSMutableArray array];
  for (id item in (NSArray *)v) {
    if ([item isKindOfClass:[NSString class]]) {
      [out addObject:(NSString *)item];
    }
  }
  return out;
}

static NSArray<NSString *> *split_csv(NSString *raw) {
  NSMutableArray<NSString *> *out = [NSMutableArray array];
  for (NSString *part in [raw componentsSeparatedByString:@","]) {
    NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) [out addObject:trimmed];
  }
  return out;
}

static NSTextField *make_label(NSString *text, NSRect frame, BOOL bold, NSColor *color) {
  NSTextField *lbl = [[NSTextField alloc] initWithFrame:frame];
  lbl.stringValue = text;
  lbl.bezeled = NO;
  lbl.drawsBackground = NO;
  lbl.editable = NO;
  lbl.selectable = NO;
  lbl.font = bold ? [NSFont boldSystemFontOfSize:13] : [NSFont systemFontOfSize:12];
  if (color) lbl.textColor = color;
  lbl.lineBreakMode = NSLineBreakByTruncatingTail;
  return lbl;
}

static NSTextField *make_field(NSRect frame, NSString *placeholder) {
  NSTextField *tf = [[NSTextField alloc] initWithFrame:frame];
  tf.placeholderString = placeholder;
  tf.font = [NSFont systemFontOfSize:12];
  tf.bezelStyle = NSTextFieldSquareBezel;
  tf.usesSingleLineMode = YES;
  tf.cell.scrollable = YES;
  tf.cell.wraps = NO;
  return tf;
}

static NSButton *make_button(NSString *title, NSRect frame, id target, SEL action) {
  NSButton *btn = [[NSButton alloc] initWithFrame:frame];
  btn.title = title;
  btn.bezelStyle = NSBezelStyleRounded;
  btn.font = [NSFont systemFontOfSize:12];
  btn.target = target;
  btn.action = action;
  return btn;
}

static NSButton *make_checkbox(NSString *title, NSRect frame) {
  NSButton *cb = [[NSButton alloc] initWithFrame:frame];
  cb.buttonType = NSButtonTypeSwitch;
  cb.title = title;
  cb.font = [NSFont systemFontOfSize:12];
  return cb;
}

@interface FlippedView : NSView
@end
@implementation FlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface VisorManagerAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) NSString *libDir;
@property (nonatomic, strong) NSDictionary *hostDefaults;
@property (nonatomic, strong) NSArray<NSDictionary *> *vms;
@property (nonatomic, strong) NSString *selectedBundleDir;
@property (nonatomic, strong) NSString *pendingSelectName;
@property (nonatomic, assign) BOOL isCreatingNew;
@property (nonatomic, assign) BOOL hasLoadedInitialState;
@property (nonatomic, assign) BOOL suppressSelectionReload;
@property (nonatomic, assign) BOOL isPopulatingForm;
@property (nonatomic, assign) BOOL hasUnsavedChanges;
@property (nonatomic, assign) BOOL pendingQuitAfterSave;
@property (nonatomic, assign) BOOL pendingStartAfterSave;
@property (nonatomic, assign) BOOL isInstallingUpdate;
@property (nonatomic, strong) NSDictionary *availableUpdate;
@property (nonatomic, strong) id<NSObject> activityToken;

@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTextField *libSubtitleLabel;
@property (nonatomic, strong) NSTableView *tableView;
@property (nonatomic, strong) NSTabView *tabView;
@property (nonatomic, strong) NSProgressIndicator *statusSpinner;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSTextField *unsavedBadge;

// Header/Footer buttons
@property (nonatomic, strong) NSButton *updateBtn;
@property (nonatomic, strong) NSButton *startStopTopBtn;
@property (nonatomic, strong) NSButton *startStopBottomBtn;
@property (nonatomic, strong) NSButton *cloneBtn;
@property (nonatomic, strong) NSButton *revealBtn;
@property (nonatomic, strong) NSButton *deleteBtn;
@property (nonatomic, strong) NSButton *saveBtn;

// General tab fields
@property (nonatomic, strong) NSTextField *nameField;
@property (nonatomic, strong) NSPopUpButton *presetPopup;
@property (nonatomic, strong) NSButton *presetGuideBtn;
@property (nonatomic, strong) NSTextField *bootModeLabel;
@property (nonatomic, strong) NSPopUpButton *bootModePopup;
@property (nonatomic, strong) NSView *generalLowerSection;
@property (nonatomic, strong) NSTextField *cpusField;
@property (nonatomic, strong) NSStepper *cpusStepper;
@property (nonatomic, strong) NSTextField *ramField;
@property (nonatomic, strong) NSPopUpButton *ramPopup;
@property (nonatomic, strong) NSTextField *widthField;
@property (nonatomic, strong) NSTextField *heightField;
@property (nonatomic, strong) NSPopUpButton *resPopup;
@property (nonatomic, strong) NSButton *guiCheck;
@property (nonatomic, strong) NSButton *gpuCheck;
@property (nonatomic, strong) NSButton *gpu3dCheck;
@property (nonatomic, strong) NSButton *audioCheck;

// Boot & Storage tab containers & fields
@property (nonatomic, strong) NSView *uefiSection;
@property (nonatomic, strong) NSView *linuxSection;
@property (nonatomic, strong) NSTextField *bootPathsNote;
@property (nonatomic, strong) NSView *disksSection;
@property (nonatomic, strong) NSView *virtioRow;
@property (nonatomic, strong) NSButton *downloadFwBtn;
@property (nonatomic, strong) NSTextField *fwField;
@property (nonatomic, strong) NSTextField *varsField;
@property (nonatomic, strong) NSTextField *kernelField;
@property (nonatomic, strong) NSTextField *initrdField;
@property (nonatomic, strong) NSTextField *cmdlineField;
@property (nonatomic, strong) NSTextField *diskField;
@property (nonatomic, strong) NSButton *diskRoCheck;
@property (nonatomic, strong) NSTextField *cdromField;
@property (nonatomic, strong) NSTextField *virtioIsoField;

// Sharing & Network tab fields
@property (nonatomic, strong) NSTextField *shareDirField;
@property (nonatomic, strong) NSTextField *shareTagField;
@property (nonatomic, strong) NSButton *shareRoCheck;
@property (nonatomic, strong) NSPopUpButton *netModePopup;
@property (nonatomic, strong) NSView *netPolicySection;
@property (nonatomic, strong) NSTextField *netAllowField;
@property (nonatomic, strong) NSTextField *netDenyField;

// Efficiency & Debug tab fields
@property (nonatomic, strong) NSTextField *idleFreezeField;
@property (nonatomic, strong) NSButton *balloonAutoCheck;
@property (nonatomic, strong) NSView *manualBalloonRow;
@property (nonatomic, strong) NSTextField *balloonTargetField;
@property (nonatomic, strong) NSView *diagSection;
@property (nonatomic, strong) NSButton *traceMmioCheck;
@property (nonatomic, strong) NSTextField *bundlePathField;
@property (nonatomic, strong) NSButton *revealLogBtn;
@property (nonatomic, strong) NSButton *openLogBtn;
@end

@implementation VisorManagerAppDelegate

- (instancetype)initWithLibDir:(NSString *)dir {
  self = [super init];
  if (self) {
    _libDir = dir ?: @"";
    _vms = @[];
    _hostDefaults = @{};
    _selectedBundleDir = @"";
    _pendingSelectName = @"";
  }
  return self;
}

- (void)sendRequest:(NSDictionary *)req {
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:req options:0 error:&err];
  if (!data || err) return;
  fwrite(data.bytes, 1, data.length, stdout);
  fputc('\n', stdout);
  fflush(stdout);
}

- (void)setStatus:(NSString *)msg isError:(BOOL)isErr {
  if (!msg || msg.length == 0) return;
  self.statusLabel.stringValue = msg;
  self.statusLabel.toolTip = msg;
  if (isErr) {
    self.statusLabel.textColor = [NSColor systemRedColor];
  } else {
    self.statusLabel.textColor = [NSColor secondaryLabelColor];
  }
  BOOL busy = !isErr && (
    [msg hasPrefix:@"Starting "] ||
    [msg hasPrefix:@"Downloading "] ||
    [msg hasPrefix:@"Checking "] ||
    [msg hasPrefix:@"Loading "] ||
    [msg hasPrefix:@"Cloning "] ||
    [msg hasPrefix:@"Creating "]
  );
  if (self.statusSpinner) {
    NSRect sf = self.statusLabel.frame;
    CGFloat footerW = self.statusLabel.superview ? self.statusLabel.superview.bounds.size.width : 980.0;
    if (busy) {
      self.statusSpinner.hidden = NO;
      [self.statusSpinner startAnimation:nil];
      sf.origin.x = 38.0;
      sf.size.width = MAX(120.0, footerW - 402.0);
    } else {
      [self.statusSpinner stopAnimation:nil];
      self.statusSpinner.hidden = YES;
      sf.origin.x = 16.0;
      sf.size.width = MAX(120.0, footerW - 380.0);
    }
    self.statusLabel.frame = sf;
  }
}

extern void visor_run_install_cli_dialog(NSWindow *parentWin);

- (void)buildMainMenu {
  NSMenu *menubar = [[NSMenu alloc] init];

  // App Menu
  NSMenuItem *appItem = [[NSMenuItem alloc] init];
  [menubar addItem:appItem];
  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Visor"];
  [appMenu addItemWithTitle:@"About Visor" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
  [appMenu addItemWithTitle:@"Check for Updates…" action:@selector(checkForUpdates:) keyEquivalent:@""];
  NSMenuItem *miInstallCli = [appMenu addItemWithTitle:@"Install Command Line Tool (visor)…" action:@selector(installCliTool:) keyEquivalent:@""];
  miInstallCli.target = self;
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Quit Visor" action:@selector(terminate:) keyEquivalent:@"q"];
  appItem.submenu = appMenu;

  // File Menu
  NSMenuItem *fileItem = [[NSMenuItem alloc] init];
  [menubar addItem:fileItem];
  NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
  [fileMenu addItemWithTitle:@"New Windows 11 VM" action:@selector(newWindows11VM:) keyEquivalent:@"n"];
  [fileMenu addItemWithTitle:@"New Linux (UEFI) VM" action:@selector(newLinuxUefiVM:) keyEquivalent:@""];
  [fileMenu addItemWithTitle:@"New Linux (Direct Kernel) VM" action:@selector(newLinuxDirectVM:) keyEquivalent:@""];
  [fileMenu addItem:[NSMenuItem separatorItem]];
  [fileMenu addItemWithTitle:@"Save" action:@selector(saveVM:) keyEquivalent:@"s"];
  [fileMenu addItemWithTitle:@"Start / Stop VM" action:@selector(toggleStartStop:) keyEquivalent:@"r"];
  [fileMenu addItemWithTitle:@"Clone VM…" action:@selector(cloneVM:) keyEquivalent:@"d"];
  [fileMenu addItemWithTitle:@"Show in Finder" action:@selector(revealVM:) keyEquivalent:@""];
  [fileMenu addItem:[NSMenuItem separatorItem]];
  [fileMenu addItemWithTitle:@"Refresh Library" action:@selector(refreshLibrary:) keyEquivalent:@"l"];
  [fileMenu addItemWithTitle:@"Download Latest UEFI Firmware…" action:@selector(downloadFirmware:) keyEquivalent:@""];
  [fileMenu addItemWithTitle:@"Delete VM…" action:@selector(deleteVM:) keyEquivalent:@""];
  fileItem.submenu = fileMenu;

  // Edit Menu (enables Cut/Copy/Paste/Select All in text fields)
  NSMenuItem *editItem = [[NSMenuItem alloc] init];
  [menubar addItem:editItem];
  NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
  [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
  [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
  [editMenu addItem:[NSMenuItem separatorItem]];
  [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
  [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
  [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
  [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
  editItem.submenu = editMenu;

  [NSApp setMainMenu:menubar];
}

- (NSView *)buildGeneralTab {
  FlippedView *v = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 0, 680, 500)];
  CGFloat y = 14;
  CGFloat lx = 16, lw = 140, fx = 164, fw = 470, rh = 32;

  [v addSubview:make_label(@"Setup Guide:", NSMakeRect(lx, y + 3, lw, 20), YES, [NSColor secondaryLabelColor])];
  self.presetGuideBtn = make_button(@"Windows 11 Setup Guide ↗", NSMakeRect(fx, y, 210, 26), self, @selector(openPresetGuide:));
  self.presetGuideBtn.toolTip = @"Open the setup manual for the selected OS preset";
  [v addSubview:self.presetGuideBtn];
  [v addSubview:make_label(@"Start here for required downloads & steps", NSMakeRect(fx + 220, y + 4, 260, 18), NO, [NSColor secondaryLabelColor])];
  y += rh + 4;

  [v addSubview:make_label(@"VM Name:", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.nameField = make_field(NSMakeRect(fx, y, fw, 24), @"e.g. Windows 11, Ubuntu ARM64, Alpine Dev");
  [v addSubview:self.nameField];
  y += rh;

  [v addSubview:make_label(@"OS Preset:", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.presetPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx, y, 220, 26) pullsDown:NO];
  [self.presetPopup addItemsWithTitles:@[@"Windows 11 ARM64", @"Linux (UEFI)", @"Linux (Direct Kernel)"]];
  self.presetPopup.target = self;
  self.presetPopup.action = @selector(presetChanged:);
  [v addSubview:self.presetPopup];
  NSButton *applyPresetBtn = make_button(@"Apply Preset Defaults", NSMakeRect(fx + 228, y, 160, 26), self, @selector(applyPresetDefaults:));
  applyPresetBtn.toolTip = @"Apply recommended CPU, RAM, display, and boot defaults for the selected OS preset";
  [v addSubview:applyPresetBtn];
  y += rh;

  self.bootModeLabel = make_label(@"Boot Mode:", NSMakeRect(lx, y + 3, lw, 20), NO, nil);
  [v addSubview:self.bootModeLabel];
  self.bootModePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx, y, 220, 26) pullsDown:NO];
  [self.bootModePopup addItemsWithTitles:@[@"UEFI Firmware (uefi)", @"Direct Linux Kernel (linux)"]];
  self.bootModePopup.target = self;
  self.bootModePopup.action = @selector(bootModeChanged:);
  [v addSubview:self.bootModePopup];
  y += rh + 8;

  FlippedView *lower = [[FlippedView alloc] initWithFrame:NSMakeRect(0, y, 680, 296)];
  CGFloat ly = 0;

  [lower addSubview:make_label(@"vCPUs:", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.cpusField = make_field(NSMakeRect(fx, ly, 70, 24), @"4");
  [lower addSubview:self.cpusField];
  self.cpusStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(fx + 74, ly, 19, 24)];
  self.cpusStepper.minValue = 1;
  self.cpusStepper.maxValue = 16;
  self.cpusStepper.increment = 1;
  self.cpusStepper.integerValue = 4;
  self.cpusStepper.target = self;
  self.cpusStepper.action = @selector(cpusStepperChanged:);
  [lower addSubview:self.cpusStepper];
  ly += rh;

  [lower addSubview:make_label(@"Memory (MiB):", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.ramField = make_field(NSMakeRect(fx, ly, 100, 24), @"4096");
  self.ramField.target = self;
  self.ramField.action = @selector(ramFieldChanged:);
  [lower addSubview:self.ramField];
  self.ramPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx + 110, ly - 1, 130, 26) pullsDown:NO];
  NSArray<NSNumber *> *ramPresets = @[@1024, @2048, @4096, @8192, @16384, @32768, @65536, @131072];
  for (NSNumber *mb in ramPresets) {
    NSString *title = [NSString stringWithFormat:@"%@ GiB", @(mb.integerValue / 1024)];
    [self.ramPopup addItemWithTitle:title];
    self.ramPopup.lastItem.tag = mb.integerValue;
  }
  [self.ramPopup addItemWithTitle:@"Custom"];
  self.ramPopup.lastItem.tag = 0;
  self.ramPopup.target = self;
  self.ramPopup.action = @selector(ramPresetChanged:);
  [lower addSubview:self.ramPopup];
  ly += rh + 8;

  [lower addSubview:make_label(@"Display Size:", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.widthField = make_field(NSMakeRect(fx, ly, 74, 24), @"1280");
  [lower addSubview:self.widthField];
  [lower addSubview:make_label(@"×", NSMakeRect(fx + 80, ly + 3, 16, 20), NO, nil)];
  self.heightField = make_field(NSMakeRect(fx + 96, ly, 74, 24), @"800");
  [lower addSubview:self.heightField];
  self.resPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx + 180, ly - 1, 290, 26) pullsDown:NO];
  const struct { int w; int h; const char *label; } resPresets[] = {
    {1024, 768,  "1024 × 768 (4:3)"},
    {1280, 720,  "1280 × 720 (16:9 HD)"},
    {1280, 800,  "1280 × 800 (16:10)"},
    {1440, 900,  "1440 × 900 (16:10)"},
    {1512, 982,  "1512 × 982 (14\" MacBook Pro)"},
    {1600, 900,  "1600 × 900 (16:9)"},
    {1680, 1050, "1680 × 1050 (16:10)"},
    {1728, 1117, "1728 × 1117 (16\" MacBook Pro)"},
    {1920, 1080, "1920 × 1080 (16:9 FHD)"},
    {1920, 1200, "1920 × 1200 (16:10 WUXGA)"},
    {2048, 1280, "2048 × 1280 (16:10)"},
    {2560, 1440, "2560 × 1440 (16:9 QHD)"},
    {2560, 1600, "2560 × 1600 (16:10 WQXGA)"},
    {3024, 1964, "3024 × 1964 (14\" Retina)"},
    {3456, 2234, "3456 × 2234 (16\" Retina)"},
    {3840, 2160, "3840 × 2160 (16:9 4K UHD)"},
  };
  for (size_t i = 0; i < sizeof(resPresets) / sizeof(resPresets[0]); i++) {
    [self.resPopup addItemWithTitle:[NSString stringWithUTF8String:resPresets[i].label]];
    self.resPopup.lastItem.tag = ((NSInteger)resPresets[i].w << 16) | (NSInteger)resPresets[i].h;
  }
  [self.resPopup addItemWithTitle:@"Custom"];
  self.resPopup.lastItem.tag = 0;
  self.resPopup.target = self;
  self.resPopup.action = @selector(resPresetChanged:);
  [lower addSubview:self.resPopup];
  ly += rh + 10;

  self.guiCheck = make_checkbox(@"Open native macOS GUI window (--gui)", NSMakeRect(fx, ly, 380, 22));
  [lower addSubview:self.guiCheck];
  ly += 28;
  self.gpuCheck = make_checkbox(@"Enable VirtIO-GPU display (--gpu)", NSMakeRect(fx, ly, 380, 22));
  [lower addSubview:self.gpuCheck];
  ly += 28;
  self.gpu3dCheck = make_checkbox(@"Enable 3D Acceleration (VirGL + Venus + Neptune on Metal)", NSMakeRect(fx, ly, 480, 22));
  self.gpu3dCheck.toolTip = @"Enables VirtIO-GPU VirGL (OpenGL ES 3.0) + Venus (Vulkan 1.4 on MoltenVK) + Neptune (Direct3D 11/DXGI on Metal) + 1 GiB host-visible SHM BAR. Works out of the box on Linux; Windows 11 requires viogpu3d.sys + Neptune UMD.";
  [lower addSubview:self.gpu3dCheck];
  ly += 28;
  self.audioCheck = make_checkbox(@"Enable Audio output (CoreAudio / USB Audio)", NSMakeRect(fx, ly, 380, 22));
  [lower addSubview:self.audioCheck];

  self.generalLowerSection = lower;
  [v addSubview:lower];

  return v;
}

- (NSView *)buildBootStorageTab {
  FlippedView *v = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 0, 680, 500)];
  CGFloat lx = 16, lw = 132, fx = 156, fw = 392, bx = 556, bw = 82, rh = 32;

  // --- Disks & Media Section (top of Boot & Storage for all presets) ---
  FlippedView *disks = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 14, 680, 142)];
  CGFloat dy = 0;
  [disks addSubview:make_label(@"Disks & Media", NSMakeRect(lx, dy, 200, 18), YES, [NSColor secondaryLabelColor])];
  dy += 22;

  [disks addSubview:make_label(@"Primary Disk:", NSMakeRect(lx, dy + 3, lw, 20), NO, nil)];
  self.diskField = make_field(NSMakeRect(fx, dy, fw - 114, 24), @"disk.img");
  [disks addSubview:self.diskField];
  NSButton *bCreateDisk = make_button(@"Create Sparse…", NSMakeRect(fx + fw - 108, dy - 1, 108, 26), self, @selector(createSparseDisk:));
  [disks addSubview:bCreateDisk];
  NSButton *bDisk = make_button(@"Browse…", NSMakeRect(bx, dy - 1, bw, 26), self, @selector(browseFile:));
  bDisk.tag = 5;
  [disks addSubview:bDisk];
  dy += 28;

  self.diskRoCheck = make_checkbox(@"Mount primary disk read-only (--disk-ro)", NSMakeRect(fx, dy, 320, 22));
  [disks addSubview:self.diskRoCheck];
  dy += 28;

  [disks addSubview:make_label(@"CD-ROM ISO:", NSMakeRect(lx, dy + 3, lw, 20), NO, nil)];
  self.cdromField = make_field(NSMakeRect(fx, dy, fw, 24), @"Optional installer or live ISO");
  [disks addSubview:self.cdromField];
  NSButton *bCd = make_button(@"Browse…", NSMakeRect(bx, dy - 1, bw, 26), self, @selector(browseFile:));
  bCd.tag = 6;
  [disks addSubview:bCd];
  dy += rh;

  // VirtIO Driver ISO row (shown only for Windows guests)
  FlippedView *vrow = [[FlippedView alloc] initWithFrame:NSMakeRect(0, dy, 680, 32)];
  [vrow addSubview:make_label(@"VirtIO Driver ISO:", NSMakeRect(lx, 3, lw, 20), NO, nil)];
  self.virtioIsoField = make_field(NSMakeRect(fx, 0, fw, 24), @"Optional virtio-win ISO for Windows guests");
  [vrow addSubview:self.virtioIsoField];
  NSButton *bVio = make_button(@"Browse…", NSMakeRect(bx, -1, bw, 26), self, @selector(browseFile:));
  bVio.tag = 7;
  [vrow addSubview:bVio];
  self.virtioRow = vrow;
  [disks addSubview:vrow];

  self.disksSection = disks;
  [v addSubview:disks];

  // --- UEFI Boot Section (below Disks & Media; shown for Windows 11 & Linux UEFI) ---
  FlippedView *uefi = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 170, 680, 94)];
  CGFloat uy = 0;
  [uefi addSubview:make_label(@"UEFI Boot", NSMakeRect(lx, uy, 200, 18), YES, [NSColor secondaryLabelColor])];
  uy += 22;

  [uefi addSubview:make_label(@"UEFI Firmware:", NSMakeRect(lx, uy + 3, lw, 20), NO, nil)];
  self.fwField = make_field(NSMakeRect(fx, uy, fw - 102, 24), @"~/Visor/AAVMF_CODE.ms.fd (click Download… to fetch latest)");
  [uefi addSubview:self.fwField];
  self.downloadFwBtn = make_button(@"Download…", NSMakeRect(fx + fw - 96, uy - 1, 96, 26), self, @selector(downloadFirmware:));
  [uefi addSubview:self.downloadFwBtn];
  NSButton *bFw = make_button(@"Browse…", NSMakeRect(bx, uy - 1, bw, 26), self, @selector(browseFile:));
  bFw.tag = 1;
  [uefi addSubview:bFw];
  uy += rh;

  [uefi addSubview:make_label(@"UEFI Vars:", NSMakeRect(lx, uy + 3, lw, 20), NO, nil)];
  self.varsField = make_field(NSMakeRect(fx, uy, fw, 24), @"vars.fd (relative to bundle or absolute path)");
  [uefi addSubview:self.varsField];
  NSButton *bVars = make_button(@"Browse…", NSMakeRect(bx, uy - 1, bw, 26), self, @selector(browseFile:));
  bVars.tag = 2;
  [uefi addSubview:bVars];
  self.uefiSection = uefi;
  [v addSubview:uefi];

  // --- Direct Linux Kernel Boot Section (below Disks & Media; shown only for Linux Direct Kernel) ---
  FlippedView *lin = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 138, 680, 126)];
  CGFloat ly = 0;
  [lin addSubview:make_label(@"Direct Linux Kernel Boot (no UEFI — all fields optional if CD-ROM ISO is set)", NSMakeRect(lx, ly, 560, 18), YES, [NSColor secondaryLabelColor])];
  ly += 22;

  [lin addSubview:make_label(@"Kernel Image:", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.kernelField = make_field(NSMakeRect(fx, ly, fw, 24), @"Optional — auto-extracted from CD-ROM ISO if blank");
  [lin addSubview:self.kernelField];
  NSButton *bKernel = make_button(@"Browse…", NSMakeRect(bx, ly - 1, bw, 26), self, @selector(browseFile:));
  bKernel.tag = 3;
  [lin addSubview:bKernel];
  ly += rh;

  [lin addSubview:make_label(@"Initrd / Initramfs:", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.initrdField = make_field(NSMakeRect(fx, ly, fw, 24), @"Optional — auto-extracted from CD-ROM ISO if blank");
  [lin addSubview:self.initrdField];
  NSButton *bInitrd = make_button(@"Browse…", NSMakeRect(bx, ly - 1, bw, 26), self, @selector(browseFile:));
  bInitrd.tag = 4;
  [lin addSubview:bInitrd];
  ly += rh;

  [lin addSubview:make_label(@"Kernel Cmdline:", NSMakeRect(lx, ly + 3, lw, 20), NO, nil)];
  self.cmdlineField = make_field(NSMakeRect(fx, ly, fw + bw + 8, 24), @"Optional — auto-detected from ISO grub.cfg if blank");
  [lin addSubview:self.cmdlineField];
  self.linuxSection = lin;
  [v addSubview:lin];

  NSTextField *note = make_label(
    @"Note: Relative filenames (such as disk.img or vars.fd) are stored inside this VM's .visorvm bundle so cloning or moving the VM keeps its own files.",
    NSMakeRect(lx, 280, 622, 34), NO, [NSColor secondaryLabelColor]);
  note.font = [NSFont systemFontOfSize:11.5];
  note.lineBreakMode = NSLineBreakByWordWrapping;
  note.usesSingleLineMode = NO;
  note.maximumNumberOfLines = 2;
  self.bootPathsNote = note;
  [v addSubview:note];

  return v;
}

- (NSView *)buildSharingNetTab {
  FlippedView *v = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 0, 680, 500)];
  CGFloat y = 16;
  CGFloat lx = 16, lw = 140, fx = 164, fw = 384, bx = 556, bw = 82, rh = 34;

  [v addSubview:make_label(@"Host Folder Sharing (VirtIO-FS)", NSMakeRect(lx, y, 300, 18), YES, [NSColor secondaryLabelColor])];
  y += 24;

  [v addSubview:make_label(@"Shared Folder:", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.shareDirField = make_field(NSMakeRect(fx, y, fw, 24), @"Optional macOS folder to share with guest");
  [v addSubview:self.shareDirField];
  NSButton *bShare = make_button(@"Browse…", NSMakeRect(bx, y - 1, bw, 26), self, @selector(browseFolder:));
  [v addSubview:bShare];
  y += rh;

  [v addSubview:make_label(@"Share Mount Tag:", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.shareTagField = make_field(NSMakeRect(fx, y, 160, 24), @"visor");
  [v addSubview:self.shareTagField];
  self.shareRoCheck = make_checkbox(@"Read-Only share (--share-ro)", NSMakeRect(fx + 178, y + 1, 220, 22));
  [v addSubview:self.shareRoCheck];
  y += rh + 18;

  [v addSubview:make_label(@"Networking (VirtIO-Net)", NSMakeRect(lx, y, 300, 18), YES, [NSColor secondaryLabelColor])];
  y += 24;

  [v addSubview:make_label(@"Network Mode:", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.netModePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fx, y, 290, 26) pullsDown:NO];
  [self.netModePopup addItemsWithTitles:@[
    @"Shared Virtual LAN (VM-to-VM + Internet)",
    @"Isolated NAT (Internet Only)",
    @"None (Airgapped)",
    @"Host Services Only (no Internet)"
  ]];
  self.netModePopup.target = self;
  self.netModePopup.action = @selector(netModeChanged:);
  [v addSubview:self.netModePopup];
  y += rh;

  FlippedView *netPol = [[FlippedView alloc] initWithFrame:NSMakeRect(0, y, 680, 74)];
  [netPol addSubview:make_label(@"Allowed Hosts:", NSMakeRect(lx, 3, lw, 20), NO, nil)];
  self.netAllowField = make_field(NSMakeRect(fx, 0, fw + bw + 8, 24), @"Optional comma-separated allowlist (e.g. github.com, *.ubuntu.com)");
  [netPol addSubview:self.netAllowField];

  [netPol addSubview:make_label(@"Denied Hosts:", NSMakeRect(lx, rh + 3, lw, 20), NO, nil)];
  self.netDenyField = make_field(NSMakeRect(fx, rh, fw + bw + 8, 24), @"Optional comma-separated denylist");
  [netPol addSubview:self.netDenyField];
  self.netPolicySection = netPol;
  [v addSubview:netPol];

  return v;
}

- (NSView *)buildEfficiencyTab {
  FlippedView *v = [[FlippedView alloc] initWithFrame:NSMakeRect(0, 0, 680, 500)];
  CGFloat y = 16;
  CGFloat lx = 16, lw = 165, fx = 188, rh = 34;

  [v addSubview:make_label(@"Battery & Memory Reclamation", NSMakeRect(lx, y, 300, 18), YES, [NSColor secondaryLabelColor])];
  y += 24;

  [v addSubview:make_label(@"Idle Auto-Freeze (ms):", NSMakeRect(lx, y + 3, lw, 20), NO, nil)];
  self.idleFreezeField = make_field(NSMakeRect(fx, y, 120, 24), @"0");
  [v addSubview:self.idleFreezeField];
  [v addSubview:make_label(@"0 = disabled (pauses hidden/idle VM for 0% host CPU)", NSMakeRect(fx + 130, y + 4, 330, 18), NO, [NSColor secondaryLabelColor])];
  y += rh;

  self.balloonAutoCheck = make_checkbox(@"Enable automatic VirtIO-Balloon memory reclamation (--balloon-auto)", NSMakeRect(fx, y, 440, 22));
  self.balloonAutoCheck.target = self;
  self.balloonAutoCheck.action = @selector(balloonAutoChanged:);
  [v addSubview:self.balloonAutoCheck];
  y += 30;

  FlippedView *mbRow = [[FlippedView alloc] initWithFrame:NSMakeRect(0, y, 680, 34)];
  [mbRow addSubview:make_label(@"Manual Balloon (MiB):", NSMakeRect(lx, 3, lw, 20), NO, nil)];
  self.balloonTargetField = make_field(NSMakeRect(fx, 0, 120, 24), @"0");
  [mbRow addSubview:self.balloonTargetField];
  [mbRow addSubview:make_label(@"0 = disabled", NSMakeRect(fx + 130, 4, 200, 18), NO, [NSColor secondaryLabelColor])];
  self.manualBalloonRow = mbRow;
  [v addSubview:mbRow];
  y += rh + 16;

  FlippedView *diag = [[FlippedView alloc] initWithFrame:NSMakeRect(0, y, 680, 160)];
  CGFloat dy = 0;
  [diag addSubview:make_label(@"Diagnostics & Bundle", NSMakeRect(lx, dy, 300, 18), YES, [NSColor secondaryLabelColor])];
  dy += 24;

  self.traceMmioCheck = make_checkbox(@"Trace MMIO exits to stdout (--trace-mmio)", NSMakeRect(fx, dy, 360, 22));
  [diag addSubview:self.traceMmioCheck];
  dy += 34;

  [diag addSubview:make_label(@"Bundle Path:", NSMakeRect(lx, dy + 3, lw, 20), NO, nil)];
  self.bundlePathField = make_field(NSMakeRect(fx, dy, 450, 24), @"(Unsaved — click Save to create in ~/Visor)");
  self.bundlePathField.editable = NO;
  self.bundlePathField.drawsBackground = NO;
  self.bundlePathField.bezeled = NO;
  self.bundlePathField.selectable = YES;
  self.bundlePathField.textColor = [NSColor secondaryLabelColor];
  [diag addSubview:self.bundlePathField];
  dy += 32;

  [diag addSubview:make_label(@"VM Log:", NSMakeRect(lx, dy + 3, lw, 20), NO, nil)];
  self.revealLogBtn = make_button(@"Show Log in Finder", NSMakeRect(fx, dy - 1, 146, 26), self, @selector(revealVMLog:));
  self.revealLogBtn.toolTip = @"Reveal vm.log (or the .visorvm bundle folder) in Finder";
  [diag addSubview:self.revealLogBtn];
  self.openLogBtn = make_button(@"Open Log", NSMakeRect(fx + 154, dy - 1, 94, 26), self, @selector(openVMLog:));
  self.openLogBtn.toolTip = @"Open vm.log in your default log viewer";
  [diag addSubview:self.openLogBtn];
  self.diagSection = diag;
  [v addSubview:diag];

  return v;
}

- (void)buildWindow {
  NSRect frame = NSMakeRect(0, 0, 980, 660);
  NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
  self.window = [[NSWindow alloc] initWithContentRect:frame
                                            styleMask:style
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
  self.window.title = @"Visor — Virtual Machines";
  self.window.minSize = NSMakeSize(900, 600);
  self.window.delegate = self;
  [self.window center];

  NSView *root = self.window.contentView;
  CGFloat W = root.bounds.size.width;
  CGFloat H = root.bounds.size.height;
  CGFloat headerH = 54;
  CGFloat footerH = 48;
  CGFloat sidebarW = 264;

  // Header bar
  NSView *header = [[NSView alloc] initWithFrame:NSMakeRect(0, H - headerH, W, headerH)];
  header.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
  [root addSubview:header];

  NSTextField *titleLbl = make_label(@"Visor Library", NSMakeRect(16, 26, 220, 20), YES, nil);
  titleLbl.font = [NSFont boldSystemFontOfSize:15];
  [header addSubview:titleLbl];
  self.libSubtitleLabel = make_label(self.libDir.length > 0 ? self.libDir : @"~/Visor", NSMakeRect(16, 7, 260, 16), NO, [NSColor secondaryLabelColor]);
  self.libSubtitleLabel.font = [NSFont systemFontOfSize:11];
  [header addSubview:self.libSubtitleLabel];

  // Top action buttons (anchored right)
  CGFloat bx = W - 16;
  NSButton *refreshBtn = make_button(@"Refresh", NSMakeRect(bx - 74, 14, 74, 28), self, @selector(refreshLibrary:));
  refreshBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:refreshBtn];
  bx -= 82;

  self.deleteBtn = make_button(@"Delete", NSMakeRect(bx - 70, 14, 70, 28), self, @selector(deleteVM:));
  self.deleteBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:self.deleteBtn];
  bx -= 78;

  self.revealBtn = make_button(@"Finder", NSMakeRect(bx - 70, 14, 70, 28), self, @selector(revealVM:));
  self.revealBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:self.revealBtn];
  bx -= 78;

  self.cloneBtn = make_button(@"Clone…", NSMakeRect(bx - 74, 14, 74, 28), self, @selector(cloneVM:));
  self.cloneBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:self.cloneBtn];
  bx -= 82;

  self.startStopTopBtn = make_button(@"Start", NSMakeRect(bx - 82, 14, 82, 28), self, @selector(toggleStartStop:));
  self.startStopTopBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:self.startStopTopBtn];
  bx -= 92;

  NSButton *newBtn = make_button(@"+ New VM ▾", NSMakeRect(bx - 104, 14, 104, 28), self, @selector(showNewVmMenu:));
  newBtn.autoresizingMask = NSViewMinXMargin;
  [header addSubview:newBtn];
  bx -= 114;

  self.updateBtn = make_button(@"Update Available", NSMakeRect(bx - 134, 14, 134, 28), self, @selector(openAvailableUpdate:));
  self.updateBtn.autoresizingMask = NSViewMinXMargin;
  self.updateBtn.bezelColor = [NSColor controlAccentColor];
  self.updateBtn.hidden = YES;
  [header addSubview:self.updateBtn];

  // Top divider
  NSBox *topLine = [[NSBox alloc] initWithFrame:NSMakeRect(0, H - headerH, W, 1)];
  topLine.boxType = NSBoxSeparator;
  topLine.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
  [root addSubview:topLine];

  // Left sidebar (table of saved .visorvm bundles)
  NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, footerH, sidebarW, H - headerH - footerH)];
  scroll.autoresizingMask = NSViewHeightSizable;
  scroll.hasVerticalScroller = YES;
  scroll.borderType = NSNoBorder;
  scroll.drawsBackground = YES;
  scroll.backgroundColor = [NSColor controlBackgroundColor];

  self.tableView = [[NSTableView alloc] initWithFrame:scroll.bounds];
  self.tableView.headerView = nil;
  self.tableView.rowHeight = 48;
  self.tableView.dataSource = self;
  self.tableView.delegate = self;
  self.tableView.target = self;
  self.tableView.doubleAction = @selector(tableDoubleClicked:);
  self.tableView.usesAlternatingRowBackgroundColors = NO;
  self.tableView.style = NSTableViewStyleSourceList;

  NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"vm"];
  col.width = sidebarW - 8;
  [self.tableView addTableColumn:col];
  scroll.documentView = self.tableView;
  [root addSubview:scroll];

  // Vertical divider
  NSBox *vLine = [[NSBox alloc] initWithFrame:NSMakeRect(sidebarW, footerH, 1, H - headerH - footerH)];
  vLine.boxType = NSBoxSeparator;
  vLine.autoresizingMask = NSViewHeightSizable;
  [root addSubview:vLine];

  // Right tabbed editor
  self.tabView = [[NSTabView alloc] initWithFrame:NSMakeRect(sidebarW + 12, footerH + 10, W - sidebarW - 24, H - headerH - footerH - 20)];
  self.tabView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

  NSTabViewItem *t1 = [[NSTabViewItem alloc] initWithIdentifier:@"general"];
  t1.label = @"General";
  t1.view = [self buildGeneralTab];
  [self.tabView addTabViewItem:t1];

  NSTabViewItem *t2 = [[NSTabViewItem alloc] initWithIdentifier:@"boot"];
  t2.label = @"Boot & Storage";
  t2.view = [self buildBootStorageTab];
  [self.tabView addTabViewItem:t2];

  NSTabViewItem *t3 = [[NSTabViewItem alloc] initWithIdentifier:@"net"];
  t3.label = @"Sharing & Network";
  t3.view = [self buildSharingNetTab];
  [self.tabView addTabViewItem:t3];

  NSTabViewItem *t4 = [[NSTabViewItem alloc] initWithIdentifier:@"eff"];
  t4.label = @"Efficiency & Debug";
  t4.view = [self buildEfficiencyTab];
  [self.tabView addTabViewItem:t4];

  [root addSubview:self.tabView];

  // Bottom divider & footer
  NSBox *botLine = [[NSBox alloc] initWithFrame:NSMakeRect(0, footerH, W, 1)];
  botLine.boxType = NSBoxSeparator;
  botLine.autoresizingMask = NSViewWidthSizable;
  [root addSubview:botLine];

  NSView *footer = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, footerH)];
  footer.autoresizingMask = NSViewWidthSizable;
  [root addSubview:footer];

  self.statusSpinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(16, 16, 16, 16)];
  self.statusSpinner.style = NSProgressIndicatorStyleSpinning;
  self.statusSpinner.controlSize = NSControlSizeSmall;
  self.statusSpinner.indeterminate = YES;
  self.statusSpinner.displayedWhenStopped = NO;
  self.statusSpinner.hidden = NO;
  [self.statusSpinner startAnimation:nil];
  [footer addSubview:self.statusSpinner];

  self.statusLabel = make_label(@"Loading library…", NSMakeRect(38, 14, W - 402, 20), NO, [NSColor secondaryLabelColor]);
  self.statusLabel.autoresizingMask = NSViewWidthSizable;
  [footer addSubview:self.statusLabel];

  self.unsavedBadge = make_label(@"● Unsaved changes", NSMakeRect(W - 356, 14, 134, 20), YES, [NSColor systemOrangeColor]);
  self.unsavedBadge.alignment = NSTextAlignmentRight;
  self.unsavedBadge.autoresizingMask = NSViewMinXMargin;
  self.unsavedBadge.hidden = YES;
  [footer addSubview:self.unsavedBadge];

  self.startStopBottomBtn = make_button(@"Start VM", NSMakeRect(W - 114, 10, 98, 28), self, @selector(toggleStartStop:));
  self.startStopBottomBtn.autoresizingMask = NSViewMinXMargin;
  [footer addSubview:self.startStopBottomBtn];

  self.saveBtn = make_button(@"Save", NSMakeRect(W - 216, 10, 94, 28), self, @selector(saveVM:));
  self.saveBtn.autoresizingMask = NSViewMinXMargin;
  [footer addSubview:self.saveBtn];

  for (NSTabViewItem *item in self.tabView.tabViewItems) {
    [self wireDirtyTrackingForView:item.view];
  }
  NSArray<NSButton *> *dirtyChecks = @[
    self.guiCheck, self.gpuCheck, self.gpu3dCheck, self.audioCheck,
    self.diskRoCheck, self.shareRoCheck, self.traceMmioCheck,
  ];
  for (NSButton *cb in dirtyChecks) {
    cb.target = self;
    cb.action = @selector(formCheckboxChanged:);
  }

  [self loadPresetIntoForm:@"linux-uefi" name:@"New Linux VM" clearBundle:YES];
  [self setDirty:NO];
  [self updateButtonStates];
}

- (void)wireDirtyTrackingForView:(NSView *)view {
  for (NSView *sub in view.subviews) {
    if ([sub isKindOfClass:[NSTextField class]]) {
      NSTextField *tf = (NSTextField *)sub;
      if (tf.editable) {
        tf.delegate = self;
      }
    } else if (sub.subviews.count > 0) {
      [self wireDirtyTrackingForView:sub];
    }
  }
}

- (void)setDirty:(BOOL)dirty {
  self.hasUnsavedChanges = dirty;
  self.window.documentEdited = dirty;
  self.window.title = dirty ? @"Visor — Virtual Machines — Edited" : @"Visor — Virtual Machines";
  self.unsavedBadge.hidden = !dirty;
  if (dirty) {
    self.saveBtn.bezelColor = [NSColor controlAccentColor];
    self.saveBtn.keyEquivalent = @"\r";
  } else {
    self.saveBtn.bezelColor = nil;
    self.saveBtn.keyEquivalent = @"";
  }
  [self updateButtonStates];
}

- (void)markDirty {
  if (self.isPopulatingForm) return;
  if (!self.hasUnsavedChanges) {
    [self setDirty:YES];
  }
}

- (void)controlTextDidChange:(NSNotification *)obj {
  if (obj.object == self.ramField) {
    [self syncRamPopupToMiB:self.ramField.integerValue];
  } else if (obj.object == self.widthField || obj.object == self.heightField) {
    [self syncResPopupToWidth:self.widthField.integerValue height:self.heightField.integerValue];
  }
  [self markDirty];
}

- (void)formCheckboxChanged:(id)sender {
  (void)sender;
  [self markDirty];
}

- (NSDictionary *)selectedVmEntry {
  if (self.selectedBundleDir.length == 0) return nil;
  for (NSDictionary *entry in self.vms) {
    if ([json_str(entry, @"bundle_dir", @"") isEqualToString:self.selectedBundleDir]) {
      return entry;
    }
  }
  return nil;
}

- (void)updateButtonStates {
  NSDictionary *entry = [self selectedVmEntry];
  BOOL hasSaved = (entry != nil && !self.isCreatingNew);
  BOOL running = hasSaved && json_bool(entry, @"running", NO);

  self.startStopTopBtn.enabled = hasSaved;
  self.startStopBottomBtn.enabled = hasSaved;
  self.startStopTopBtn.title = running ? @"Stop" : @"Start";
  self.startStopBottomBtn.title = running ? @"Stop VM" : @"Start VM";
  self.cloneBtn.enabled = hasSaved && !running;
  self.revealBtn.enabled = hasSaved;
  self.deleteBtn.enabled = hasSaved && !running;
  BOOL hasLog = hasSaved && self.selectedBundleDir.length > 0 &&
                [[NSFileManager defaultManager] fileExistsAtPath:[self.selectedBundleDir stringByAppendingPathComponent:@"vm.log"]];
  self.revealLogBtn.enabled = hasSaved;
  self.openLogBtn.enabled = hasLog;
  if (self.isCreatingNew) {
    self.saveBtn.title = @"Create VM";
  } else {
    self.saveBtn.title = self.hasUnsavedChanges ? @"Save*" : @"Save";
  }
}

- (void)updateBootFieldHints {
  BOOL isWindows = (self.presetPopup.indexOfSelectedItem == 0);
  if (isWindows) {
    [self.bootModePopup selectItemAtIndex:0];
  }
  self.bootModeLabel.hidden = isWindows;
  self.bootModePopup.hidden = isWindows;

  // Reflow General tab rows below Boot Mode cleanly when Boot Mode is hidden.
  NSRect glf = self.generalLowerSection.frame;
  glf.origin.y = isWindows ? (14.0 + 36.0 + 32.0 + 32.0 + 8.0) : (14.0 + 36.0 + 32.0 + 32.0 + 32.0 + 8.0);
  self.generalLowerSection.frame = glf;

  BOOL isLinuxDirect = (!isWindows && self.bootModePopup.indexOfSelectedItem == 1);
  self.diskField.placeholderString = isLinuxDirect
    ? @"Optional — click Create Sparse… to add a virtual drive"
    : @"disk.img (auto-created on Save)";
  if (isWindows) {
    self.presetGuideBtn.title = @"Windows 11 Setup Guide ↗";
    self.presetGuideBtn.toolTip = @"Open the Windows 11 ARM64 setup and VirtIO driver manual";
  } else if (isLinuxDirect) {
    self.presetGuideBtn.title = @"Linux Direct Setup Guide ↗";
    self.presetGuideBtn.toolTip = @"Open the Linux ARM64 Direct Kernel Boot setup manual";
  } else {
    self.presetGuideBtn.title = @"Linux UEFI Setup Guide ↗";
    self.presetGuideBtn.toolTip = @"Open the Linux ARM64 UEFI ISO setup manual";
  }
  self.presetGuideBtn.hidden = NO;
  self.uefiSection.hidden = isLinuxDirect;
  self.linuxSection.hidden = !isLinuxDirect;
  self.virtioRow.hidden = !isWindows;
  self.gpu3dCheck.enabled = YES;

  // Keep Disks & Media at the top and reflow whichever boot section is visible right below it.
  CGFloat disksH = isWindows ? 142.0 : 110.0;
  NSRect df = self.disksSection.frame;
  df.origin.y = 14.0;
  df.size.height = disksH;
  self.disksSection.frame = df;

  CGFloat bootY = 14.0 + disksH + 14.0;
  NSRect uf = self.uefiSection.frame;
  uf.origin.y = bootY;
  self.uefiSection.frame = uf;
  NSRect lf = self.linuxSection.frame;
  lf.origin.y = bootY;
  self.linuxSection.frame = lf;

  CGFloat bootH = isLinuxDirect ? 126.0 : 94.0;
  NSRect nf = self.bootPathsNote.frame;
  nf.origin.y = bootY + bootH + 14.0;
  self.bootPathsNote.frame = nf;

  // Hide network host allow/deny lists when Network Mode is None (Airgapped).
  BOOL isAirgapped = (self.netModePopup.indexOfSelectedItem >= 2);
  self.netPolicySection.hidden = isAirgapped;

  // Hide manual balloon target when automatic VirtIO-Balloon is enabled.
  BOOL isBalloonAuto = (self.balloonAutoCheck.state == NSControlStateValueOn);
  self.manualBalloonRow.hidden = isBalloonAuto;
  NSRect diagF = self.diagSection.frame;
  diagF.origin.y = isBalloonAuto ? (16.0 + 24.0 + 34.0 + 30.0 + 16.0) : (16.0 + 24.0 + 34.0 + 30.0 + 34.0 + 16.0);
  self.diagSection.frame = diagF;
}

- (void)populateFormFromConfig:(NSDictionary *)cfg bundleDir:(NSString *)bdir {
  self.isPopulatingForm = YES;
  self.nameField.stringValue = json_str(cfg, @"name", @"New VM");
  NSString *preset = json_str(cfg, @"os_preset", @"linux-uefi");
  if ([preset isEqualToString:@"windows11"]) [self.presetPopup selectItemAtIndex:0];
  else if ([preset isEqualToString:@"linux-direct"]) [self.presetPopup selectItemAtIndex:2];
  else [self.presetPopup selectItemAtIndex:1];

  NSString *bm = json_str(cfg, @"boot_mode", @"uefi");
  [self.bootModePopup selectItemAtIndex:([bm isEqualToString:@"linux"] ? 1 : 0)];

  NSInteger cpus = json_int(cfg, @"cpus", 4);
  if (cpus < 1) cpus = 1;
  self.cpusField.stringValue = [NSString stringWithFormat:@"%ld", (long)cpus];
  self.cpusStepper.integerValue = cpus;
  NSInteger ramMb = json_int(cfg, @"ram_mb", 4096);
  self.ramField.stringValue = [NSString stringWithFormat:@"%ld", (long)ramMb];
  [self syncRamPopupToMiB:ramMb];
  NSInteger dispW = json_int(cfg, @"width", 1280);
  NSInteger dispH = json_int(cfg, @"height", 800);
  self.widthField.stringValue = [NSString stringWithFormat:@"%ld", (long)dispW];
  self.heightField.stringValue = [NSString stringWithFormat:@"%ld", (long)dispH];
  [self syncResPopupToWidth:dispW height:dispH];
  self.guiCheck.state = json_bool(cfg, @"gui", YES) ? NSControlStateValueOn : NSControlStateValueOff;
  self.gpuCheck.state = json_bool(cfg, @"enable_gpu", YES) ? NSControlStateValueOn : NSControlStateValueOff;
  self.gpu3dCheck.state = json_bool(cfg, @"gpu_3d", NO) ? NSControlStateValueOn : NSControlStateValueOff;
  self.gpu3dCheck.enabled = YES;
  self.audioCheck.state = json_bool(cfg, @"audio", YES) ? NSControlStateValueOn : NSControlStateValueOff;

  self.fwField.stringValue = json_str(cfg, @"fw_path", @"");
  self.varsField.stringValue = json_str(cfg, @"vars_path", @"");
  self.kernelField.stringValue = json_str(cfg, @"kernel_path", @"");
  self.initrdField.stringValue = json_str(cfg, @"initrd_path", @"");
  self.cmdlineField.stringValue = json_str(cfg, @"cmdline", @"");
  self.diskField.stringValue = json_str(cfg, @"disk_path", @"");
  self.diskRoCheck.state = json_bool(cfg, @"disk_ro", NO) ? NSControlStateValueOn : NSControlStateValueOff;
  self.cdromField.stringValue = json_str(cfg, @"cdrom_path", @"");
  self.virtioIsoField.stringValue = json_str(cfg, @"virtio_iso_path", @"");

  self.shareDirField.stringValue = json_str(cfg, @"share_dir", @"");
  self.shareTagField.stringValue = json_str(cfg, @"share_tag", @"visor");
  self.shareRoCheck.state = json_bool(cfg, @"share_ro", NO) ? NSControlStateValueOn : NSControlStateValueOff;
  NSString *nm = json_str(cfg, @"net_mode", @"shared");
  NSInteger nmIdx = 0;
  if ([nm isEqualToString:@"nat"]) nmIdx = 1;
  else if ([nm isEqualToString:@"none"]) nmIdx = 2;
  else if ([nm isEqualToString:@"host-only"]) nmIdx = 3;
  [self.netModePopup selectItemAtIndex:nmIdx];
  self.netAllowField.stringValue = [json_str_list(cfg, @"net_allow") componentsJoinedByString:@", "];
  self.netDenyField.stringValue = [json_str_list(cfg, @"net_deny") componentsJoinedByString:@", "];

  self.idleFreezeField.stringValue = [NSString stringWithFormat:@"%ld", (long)json_int(cfg, @"idle_freeze_ms", 0)];
  self.balloonAutoCheck.state = json_bool(cfg, @"balloon_auto", YES) ? NSControlStateValueOn : NSControlStateValueOff;
  self.balloonTargetField.stringValue = [NSString stringWithFormat:@"%ld", (long)json_int(cfg, @"balloon_target_mb", 0)];
  self.traceMmioCheck.state = json_bool(cfg, @"trace_mmio", NO) ? NSControlStateValueOn : NSControlStateValueOff;

  if (bdir.length > 0) {
    self.bundlePathField.stringValue = bdir;
  } else {
    self.bundlePathField.stringValue = @"(Unsaved — click Create VM to save in ~/Visor)";
  }
  [self updateBootFieldHints];
  self.isPopulatingForm = NO;
  [self setDirty:NO];
}

- (NSDictionary *)collectConfigFromForm {
  NSString *preset = @"linux-uefi";
  if (self.presetPopup.indexOfSelectedItem == 0) preset = @"windows11";
  else if (self.presetPopup.indexOfSelectedItem == 2) preset = @"linux-direct";

  NSString *bootMode = (self.bootModePopup.indexOfSelectedItem == 1) ? @"linux" : @"uefi";
  NSInteger cpus = MAX(1, self.cpusField.integerValue);
  NSInteger ramMb = MAX(128, self.ramField.integerValue);
  NSInteger w = MAX(640, self.widthField.integerValue);
  NSInteger h = MAX(480, self.heightField.integerValue);
  NSString *name = [self.nameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (name.length == 0) name = @"New VM";

  NSString *tag = [self.shareTagField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (tag.length == 0) tag = @"visor";

  return @{
    @"version": @1,
    @"name": name,
    @"os_preset": preset,
    @"boot_mode": bootMode,
    @"cpus": @(cpus),
    @"ram_mb": @(ramMb),
    @"gui": (self.guiCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"enable_gpu": (self.gpuCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"gpu_3d": (self.gpu3dCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"ramfb": [preset isEqualToString:@"windows11"] ? @YES : @NO,
    @"width": @(w),
    @"height": @(h),
    @"audio": (self.audioCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"fw_path": [self.fwField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"vars_path": [self.varsField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"kernel_path": [self.kernelField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"initrd_path": [self.initrdField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"cmdline": [self.cmdlineField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"disk_path": [self.diskField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"disk_ro": (self.diskRoCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"cdrom_path": [self.cdromField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"virtio_iso_path": [self.virtioIsoField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"share_dir": [self.shareDirField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]],
    @"share_tag": tag,
    @"share_ro": (self.shareRoCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"net_mode": @[@"shared", @"nat", @"none", @"host-only"][MAX(0, MIN(3, self.netModePopup.indexOfSelectedItem))],
    @"net_allow": split_csv(self.netAllowField.stringValue),
    @"net_deny": split_csv(self.netDenyField.stringValue),
    @"idle_freeze_ms": @(MAX(0, self.idleFreezeField.integerValue)),
    @"balloon_auto": (self.balloonAutoCheck.state == NSControlStateValueOn) ? @YES : @NO,
    @"balloon_target_mb": @(MAX(0, self.balloonTargetField.integerValue)),
    @"trace_mmio": (self.traceMmioCheck.state == NSControlStateValueOn) ? @YES : @NO,
  };
}

- (void)loadPresetIntoForm:(NSString *)preset name:(NSString *)name clearBundle:(BOOL)clearBundle {
  NSString *uefiFw = json_str(self.hostDefaults, @"uefi_fw", @"");
  NSString *winFw = json_str(self.hostDefaults, @"win11_fw", uefiFw);
  NSDictionary *cfg;
  if ([preset isEqualToString:@"windows11"]) {
    cfg = @{
      @"name": name,
      @"os_preset": @"windows11",
      @"boot_mode": @"uefi",
      @"cpus": @4,
      @"ram_mb": @4096,
      @"gui": @YES,
      @"enable_gpu": @YES,
      @"gpu_3d": @NO,
      @"width": @1280,
      @"height": @800,
      @"audio": @YES,
      @"fw_path": winFw,
      @"vars_path": @"vars.fd",
      @"disk_path": @"disk.img",
      @"share_tag": @"visor",
      @"net_mode": @"shared",
      @"balloon_auto": @YES,
    };
  } else if ([preset isEqualToString:@"linux-direct"]) {
    cfg = @{
      @"name": name,
      @"os_preset": @"linux-direct",
      @"boot_mode": @"linux",
      @"cpus": @4,
      @"ram_mb": @4096,
      @"gui": @YES,
      @"enable_gpu": @YES,
      @"gpu_3d": @YES,
      @"width": @1280,
      @"height": @800,
      @"audio": @YES,
      @"cmdline": @"",
      @"share_tag": @"visor",
      @"net_mode": @"shared",
      @"balloon_auto": @YES,
    };
  } else {
    cfg = @{
      @"name": name,
      @"os_preset": @"linux-uefi",
      @"boot_mode": @"uefi",
      @"cpus": @4,
      @"ram_mb": @4096,
      @"gui": @YES,
      @"enable_gpu": @YES,
      @"gpu_3d": @YES,
      @"width": @1280,
      @"height": @800,
      @"audio": @YES,
      @"fw_path": uefiFw,
      @"vars_path": @"vars.fd",
      @"disk_path": @"disk.img",
      @"share_tag": @"visor",
      @"net_mode": @"shared",
      @"balloon_auto": @YES,
    };
  }
  if (clearBundle) {
    self.isCreatingNew = YES;
    self.selectedBundleDir = @"";
    self.suppressSelectionReload = YES;
    [self.tableView deselectAll:nil];
    self.suppressSelectionReload = NO;
  }
  [self populateFormFromConfig:cfg bundleDir:self.selectedBundleDir];
  [self updateButtonStates];
  [self.window makeFirstResponder:self.nameField];
}

// --- UI Actions ---

- (void)showNewVmMenu:(id)sender {
  NSButton *btn = (NSButton *)sender;
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"New VM"];
  [menu addItemWithTitle:@"Windows 11 ARM64 (UEFI)" action:@selector(newWindows11VM:) keyEquivalent:@""];
  [menu addItemWithTitle:@"Linux (UEFI)" action:@selector(newLinuxUefiVM:) keyEquivalent:@""];
  [menu addItemWithTitle:@"Linux (Direct Kernel)" action:@selector(newLinuxDirectVM:) keyEquivalent:@""];
  [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, btn.bounds.size.height + 4) inView:btn];
}

- (void)newWindows11VM:(id)sender {
  (void)sender;
  [self loadPresetIntoForm:@"windows11" name:@"Windows 11" clearBundle:YES];
  [self setStatus:@"Configure your new Windows 11 VM, then click Create VM." isError:NO];
}

- (void)newLinuxUefiVM:(id)sender {
  (void)sender;
  [self loadPresetIntoForm:@"linux-uefi" name:@"Linux ARM64" clearBundle:YES];
  [self setStatus:@"Configure your new Linux (UEFI) VM, then click Create VM." isError:NO];
}

- (void)newLinuxDirectVM:(id)sender {
  (void)sender;
  [self loadPresetIntoForm:@"linux-direct" name:@"Linux Direct" clearBundle:YES];
  [self setStatus:@"Attach a Linux ARM64 CD-ROM ISO (kernel, initrd, and cmdline auto-detect) or pick a custom kernel, then click Create VM." isError:NO];
}

- (void)openPresetGuide:(id)sender {
  (void)sender;
  BOOL isWindows = (self.presetPopup.indexOfSelectedItem == 0);
  BOOL isLinuxDirect = (!isWindows && self.bootModePopup.indexOfSelectedItem == 1);
  NSString *anchor = @"8-windows-11-arm64--host--guest-integration";
  if (isLinuxDirect) {
    anchor = @"linux-direct-kernel-setup";
  } else if (!isWindows) {
    anchor = @"linux-uefi-setup";
  }
  NSString *urlStr = [NSString stringWithFormat:@"https://github.com/xo-lang/visor/blob/main/MANUAL.md#%@", anchor];
  NSURL *url = [NSURL URLWithString:urlStr];
  if (url) {
    [[NSWorkspace sharedWorkspace] openURL:url];
  }
}

- (void)applyPresetDefaults:(id)sender {
  (void)sender;
  NSString *preset = @"linux-uefi";
  if (self.presetPopup.indexOfSelectedItem == 0) preset = @"windows11";
  else if (self.presetPopup.indexOfSelectedItem == 2) preset = @"linux-direct";
  NSString *curName = self.nameField.stringValue.length > 0 ? self.nameField.stringValue : @"New VM";
  [self loadPresetIntoForm:preset name:curName clearBundle:self.isCreatingNew];
  [self markDirty];
}

- (void)presetChanged:(id)sender {
  (void)sender;
  NSString *uefiFw = json_str(self.hostDefaults, @"uefi_fw", @"");
  NSString *winFw = json_str(self.hostDefaults, @"win11_fw", uefiFw);
  NSString *curFw = [self.fwField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  BOOL isDefaultFw = (curFw.length == 0 || [curFw isEqualToString:uefiFw] || [curFw isEqualToString:winFw]);

  if (self.presetPopup.indexOfSelectedItem == 0) {
    [self.bootModePopup selectItemAtIndex:0];
    if (isDefaultFw && winFw.length > 0) self.fwField.stringValue = winFw;
  } else if (self.presetPopup.indexOfSelectedItem == 1) {
    [self.bootModePopup selectItemAtIndex:0];
    if (isDefaultFw && uefiFw.length > 0) self.fwField.stringValue = uefiFw;
  } else if (self.presetPopup.indexOfSelectedItem == 2) {
    [self.bootModePopup selectItemAtIndex:1];
  }
  [self updateBootFieldHints];
  [self markDirty];
}

- (void)bootModeChanged:(id)sender {
  (void)sender;
  if (self.presetPopup.indexOfSelectedItem != 0) {
    if (self.bootModePopup.indexOfSelectedItem == 1) {
      [self.presetPopup selectItemAtIndex:2];
    } else {
      [self.presetPopup selectItemAtIndex:1];
    }
  }
  [self updateBootFieldHints];
  [self markDirty];
}

- (void)netModeChanged:(id)sender {
  (void)sender;
  [self updateBootFieldHints];
  [self markDirty];
}

- (void)balloonAutoChanged:(id)sender {
  (void)sender;
  [self updateBootFieldHints];
  [self markDirty];
}

- (void)downloadFirmware:(id)sender {
  (void)sender;
  self.downloadFwBtn.enabled = NO;
  self.downloadFwBtn.title = @"Downloading…";
  [self setStatus:@"Downloading latest official ARM64 UEFI Secure Boot firmware (AAVMF)…" isError:NO];
  [self sendRequest:@{@"action": @"pull_firmware"}];
}

- (void)cpusStepperChanged:(id)sender {
  (void)sender;
  self.cpusField.stringValue = [NSString stringWithFormat:@"%ld", (long)self.cpusStepper.integerValue];
  [self markDirty];
}

- (void)syncRamPopupToMiB:(NSInteger)ramMb {
  for (NSInteger i = 0; i < self.ramPopup.numberOfItems; i++) {
    NSMenuItem *item = [self.ramPopup itemAtIndex:i];
    if (item.tag > 0 && item.tag == ramMb) {
      [self.ramPopup selectItemAtIndex:i];
      return;
    }
  }
  [self.ramPopup selectItemAtIndex:(self.ramPopup.numberOfItems - 1)];
}

- (void)ramPresetChanged:(id)sender {
  (void)sender;
  NSInteger mb = self.ramPopup.selectedItem.tag;
  if (mb > 0) {
    self.ramField.stringValue = [NSString stringWithFormat:@"%ld", (long)mb];
    [self markDirty];
  }
}

- (void)ramFieldChanged:(id)sender {
  (void)sender;
  [self syncRamPopupToMiB:self.ramField.integerValue];
  [self markDirty];
}

- (void)syncResPopupToWidth:(NSInteger)w height:(NSInteger)h {
  NSInteger targetTag = ((w & 0xffff) << 16) | (h & 0xffff);
  for (NSInteger i = 0; i < self.resPopup.numberOfItems; i++) {
    if (self.resPopup.itemArray[i].tag == targetTag && targetTag > 0) {
      [self.resPopup selectItemAtIndex:i];
      return;
    }
  }
  [self.resPopup selectItemAtIndex:(self.resPopup.numberOfItems - 1)];
}

- (void)resPresetChanged:(id)sender {
  (void)sender;
  NSInteger tag = self.resPopup.selectedItem.tag;
  if (tag > 0) {
    NSInteger w = (tag >> 16) & 0xffff;
    NSInteger h = tag & 0xffff;
    self.widthField.stringValue = [NSString stringWithFormat:@"%ld", (long)w];
    self.heightField.stringValue = [NSString stringWithFormat:@"%ld", (long)h];
    [self markDirty];
  }
}

- (NSURL *)initialDirectoryForPath:(NSString *)raw isFolder:(BOOL)isFolder fallbackDir:(NSString *)fallbackDir {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  NSString *candidate = nil;

  if (trimmed.length > 0) {
    NSString *expanded = [trimmed stringByExpandingTildeInPath];
    if (![expanded hasPrefix:@"/"]) {
      NSString *base = (self.selectedBundleDir.length > 0) ? self.selectedBundleDir : self.libDir;
      if (base.length > 0) {
        expanded = [base stringByAppendingPathComponent:expanded];
      }
    }
    BOOL isDir = NO;
    if (isFolder && [fm fileExistsAtPath:expanded isDirectory:&isDir] && isDir) {
      candidate = expanded;
    } else {
      candidate = [expanded stringByDeletingLastPathComponent];
    }
  } else if (fallbackDir.length > 0) {
    candidate = fallbackDir;
  }

  while (candidate.length > 1) {
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:candidate isDirectory:&isDir] && isDir) {
      return [NSURL fileURLWithPath:candidate isDirectory:YES];
    }
    NSString *parent = [candidate stringByDeletingLastPathComponent];
    if ([parent isEqualToString:candidate]) break;
    candidate = parent;
  }
  return nil;
}

- (void)browseFile:(id)sender {
  NSButton *b = (NSButton *)sender;
  NSString *curPath = @"";
  NSString *fallbackDir = self.libDir;
  switch (b.tag) {
    case 1: curPath = self.fwField.stringValue; fallbackDir = self.libDir; break;
    case 2: curPath = self.varsField.stringValue; fallbackDir = self.selectedBundleDir.length > 0 ? self.selectedBundleDir : self.libDir; break;
    case 3: curPath = self.kernelField.stringValue; fallbackDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"]; break;
    case 4: curPath = self.initrdField.stringValue; fallbackDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"]; break;
    case 5: curPath = self.diskField.stringValue; fallbackDir = self.selectedBundleDir.length > 0 ? self.selectedBundleDir : self.libDir; break;
    case 6: curPath = self.cdromField.stringValue; fallbackDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"]; break;
    case 7: curPath = self.virtioIsoField.stringValue; fallbackDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"]; break;
    default: break;
  }

  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.canChooseFiles = YES;
  panel.canChooseDirectories = NO;
  panel.allowsMultipleSelection = NO;
  panel.treatsFilePackagesAsDirectories = YES;
  NSURL *initDir = [self initialDirectoryForPath:curPath isFolder:NO fallbackDir:fallbackDir];
  if (initDir) {
    panel.directoryURL = initDir;
  }
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    NSString *p = panel.URL.path;
    switch (b.tag) {
      case 1: self.fwField.stringValue = p; break;
      case 2: self.varsField.stringValue = p; break;
      case 3: self.kernelField.stringValue = p; break;
      case 4: self.initrdField.stringValue = p; break;
      case 5: self.diskField.stringValue = p; break;
      case 6: self.cdromField.stringValue = p; break;
      case 7: self.virtioIsoField.stringValue = p; break;
      default: break;
    }
    [self markDirty];
  }
}

- (void)browseFolder:(id)sender {
  (void)sender;
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.canChooseFiles = NO;
  panel.canChooseDirectories = YES;
  panel.allowsMultipleSelection = NO;
  NSURL *initDir = [self initialDirectoryForPath:self.shareDirField.stringValue isFolder:YES fallbackDir:NSHomeDirectory()];
  if (initDir) {
    panel.directoryURL = initDir;
  }
  if ([panel runModal] == NSModalResponseOK && panel.URL) {
    self.shareDirField.stringValue = panel.URL.path;
    [self markDirty];
  }
}

- (void)createSparseDisk:(id)sender {
  (void)sender;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Create Sparse Disk Image";
  alert.informativeText = @"Enter the virtual disk size in GiB (APFS sparse — uses almost zero space until written):";
  [alert addButtonWithTitle:@"Create"];
  [alert addButtonWithTitle:@"Cancel"];
  NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 140, 24)];
  input.stringValue = @"64";
  alert.accessoryView = input;
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    NSInteger gb = input.integerValue;
    if (gb <= 0 || gb > 4096) {
      [self setStatus:@"Disk size must be between 1 and 4096 GiB." isError:YES];
      return;
    }
    self.diskField.stringValue = @"disk.img";
    NSDictionary *cfg = [self collectConfigFromForm];
    self.pendingSelectName = cfg[@"name"];
    [self sendRequest:@{
      @"action": @"save",
      @"bundle_dir": self.isCreatingNew ? @"" : (self.selectedBundleDir ?: @""),
      @"disk_gb": @(gb),
      @"config": cfg,
    }];
  }
}

- (void)saveVM:(id)sender {
  (void)sender;
  NSDictionary *cfg = [self collectConfigFromForm];
  self.pendingSelectName = cfg[@"name"];
  [self sendRequest:@{
    @"action": @"save",
    @"bundle_dir": self.isCreatingNew ? @"" : (self.selectedBundleDir ?: @""),
    @"disk_gb": @0,
    @"config": cfg,
  }];
}

- (void)revealVMLog:(id)sender {
  (void)sender;
  if (self.selectedBundleDir.length == 0) return;
  NSString *logPath = [self.selectedBundleDir stringByAppendingPathComponent:@"vm.log"];
  if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:logPath]]];
  } else {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.selectedBundleDir]];
  }
}

- (void)openVMLog:(id)sender {
  (void)sender;
  if (self.selectedBundleDir.length == 0) return;
  NSString *logPath = [self.selectedBundleDir stringByAppendingPathComponent:@"vm.log"];
  if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:logPath]];
  } else {
    [self setStatus:@"No vm.log yet — start this VM once to generate a log." isError:NO];
  }
}

- (void)toggleStartStop:(id)sender {
  (void)sender;
  NSDictionary *entry = [self selectedVmEntry];
  if (!entry) return;
  BOOL running = json_bool(entry, @"running", NO);
  if (!running && self.hasUnsavedChanges) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Save Changes Before Starting?";
    alert.informativeText = @"You have unsaved configuration changes for this VM. Save them before starting?";
    [alert addButtonWithTitle:@"Save & Start"];
    [alert addButtonWithTitle:@"Start Without Saving"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse r = [alert runModal];
    if (r == NSAlertThirdButtonReturn) return;
    if (r == NSAlertFirstButtonReturn) {
      self.pendingStartAfterSave = YES;
      [self saveVM:nil];
      return;
    }
  }
  if (!running) {
    [self setStatus:@"Starting VM…" isError:NO];
  }
  [self sendRequest:@{
    @"action": running ? @"stop" : @"start",
    @"bundle_dir": self.selectedBundleDir,
  }];
}

- (void)tableDoubleClicked:(id)sender {
  (void)sender;
  NSDictionary *entry = [self selectedVmEntry];
  if (!entry) return;
  if (!json_bool(entry, @"running", NO)) {
    [self setStatus:@"Starting VM…" isError:NO];
    [self sendRequest:@{
      @"action": @"start",
      @"bundle_dir": self.selectedBundleDir,
    }];
  }
}

- (void)cloneVM:(id)sender {
  (void)sender;
  NSDictionary *entry = [self selectedVmEntry];
  if (!entry) return;
  NSString *curName = json_str(entry[@"config"], @"name", @"VM");
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = [NSString stringWithFormat:@"Clone \"%@\"", curName];
  alert.informativeText = @"Uses APFS Copy-on-Write so cloning a 64 GiB disk is nearly instant and uses zero extra space:";
  [alert addButtonWithTitle:@"Clone"];
  [alert addButtonWithTitle:@"Cancel"];
  NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
  input.stringValue = [NSString stringWithFormat:@"%@ Copy", curName];
  alert.accessoryView = input;
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    NSString *newName = [input.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (newName.length == 0) return;
    self.pendingSelectName = newName;
    [self sendRequest:@{
      @"action": @"clone",
      @"bundle_dir": self.selectedBundleDir,
      @"name": newName,
    }];
  }
}

- (void)revealVM:(id)sender {
  (void)sender;
  if (self.selectedBundleDir.length == 0) return;
  [self sendRequest:@{
    @"action": @"reveal",
    @"bundle_dir": self.selectedBundleDir,
  }];
}

- (void)deleteVM:(id)sender {
  (void)sender;
  NSDictionary *entry = [self selectedVmEntry];
  if (!entry) return;
  NSString *curName = json_str(entry[@"config"], @"name", @"VM");
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = [NSString stringWithFormat:@"Delete \"%@\"?", curName];
  alert.informativeText = [NSString stringWithFormat:@"This permanently deletes the bundle folder and any disk image stored inside:\n%@", self.selectedBundleDir];
  [alert addButtonWithTitle:@"Delete"];
  [alert addButtonWithTitle:@"Cancel"];
  if ([alert runModal] == NSAlertFirstButtonReturn) {
    NSString *bdir = self.selectedBundleDir;
    self.selectedBundleDir = @"";
    [self sendRequest:@{
      @"action": @"delete",
      @"bundle_dir": bdir,
    }];
  }
}

- (void)refreshLibrary:(id)sender {
  (void)sender;
  [self sendRequest:@{@"action": @"list"}];
}

- (void)installCliTool:(id)sender {
  (void)sender;
  visor_run_install_cli_dialog(self.window);
}

- (void)checkForUpdates:(id)sender {
  (void)sender;
  if (self.isInstallingUpdate) return;
  [self setStatus:@"Checking for Visor updates…" isError:NO];
  [self sendRequest:@{@"action": @"check_update"}];
}

- (void)openAvailableUpdate:(id)sender {
  (void)sender;
  if (self.isInstallingUpdate) return;
  if (self.availableUpdate) {
    [self showUpdateDialogForInfo:self.availableUpdate];
  } else {
    [self checkForUpdates:nil];
  }
}

- (void)showUpdateDialogForInfo:(NSDictionary *)info {
  NSString *cur = json_str(info, @"current_version", @"");
  NSString *latest = json_str(info, @"latest_version", @"");
  NSString *relUrl = json_str(info, @"release_url", @"");
  NSString *notes = json_str(info, @"release_notes", @"");
  NSString *kind = json_str(info, @"install_kind", @"dev");

  if (notes.length > 600) {
    notes = [[notes substringToIndex:600] stringByAppendingString:@"…"];
  }
  NSString *body = [NSString stringWithFormat:@"Visor v%@ is available (you have v%@).\n\nThe update is verified with SHA-256 and Apple Developer ID code signing before installation. Running VMs stay alive in their own processes.", latest, cur];
  if (notes.length > 0) {
    body = [NSString stringWithFormat:@"%@\n\n%@", body, notes];
  }

  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = [NSString stringWithFormat:@"Update Visor to v%@?", latest];
  alert.informativeText = body;
  BOOL canInstallInPlace = ![kind isEqualToString:@"dev"];
  if (canInstallInPlace) {
    [alert addButtonWithTitle:@"Download & Install"];
    [alert addButtonWithTitle:@"View Release Page"];
    [alert addButtonWithTitle:@"Later"];
  } else {
    [alert addButtonWithTitle:@"View Release Page"];
    [alert addButtonWithTitle:@"Close"];
  }

  NSModalResponse r = [alert runModal];
  if (canInstallInPlace) {
    if (r == NSAlertFirstButtonReturn) {
      self.isInstallingUpdate = YES;
      self.updateBtn.enabled = NO;
      self.updateBtn.title = @"Updating…";
      [self setStatus:[NSString stringWithFormat:@"Downloading and verifying Visor v%@…", latest] isError:NO];
      [self sendRequest:@{@"action": @"install_update"}];
    } else if (r == NSAlertSecondButtonReturn && relUrl.length > 0) {
      [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:relUrl]];
    }
  } else if (r == NSAlertFirstButtonReturn && relUrl.length > 0) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:relUrl]];
  }
}

// --- Incoming State Handler ---

- (void)handleBackendResponse:(NSDictionary *)resp {
  BOOL ok = json_bool(resp, @"ok", YES);
  NSString *ev = json_str(resp, @"event", @"state");
  NSString *msg = json_str(resp, @"message", @"");
  if ([resp[@"defaults"] isKindOfClass:[NSDictionary class]]) {
    self.hostDefaults = resp[@"defaults"];
    NSString *ld = json_str(self.hostDefaults, @"lib_dir", @"");
    if (ld.length > 0) {
      self.libDir = ld;
      self.libSubtitleLabel.stringValue = ld;
    }
  }
  NSArray *vms = [resp[@"vms"] isKindOfClass:[NSArray class]] ? resp[@"vms"] : @[];
  self.vms = vms;
  [self setStatus:msg isError:!ok];
  if (!ok && ([msg hasPrefix:@"VM failed:"] || [msg hasPrefix:@"VM exited"])) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"Could Not Start VM";
    alert.informativeText = msg;
    [alert addButtonWithTitle:@"OK"];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
  }

  if ([ev isEqualToString:@"firmware_pulled"]) {
    self.downloadFwBtn.enabled = YES;
    self.downloadFwBtn.title = @"Download…";
    if (ok) {
      BOOL isWindows = (self.presetPopup.indexOfSelectedItem == 0);
      NSString *fwPath = isWindows
        ? json_str(self.hostDefaults, @"win11_fw", @"")
        : json_str(self.hostDefaults, @"uefi_fw", @"");
      if (fwPath.length > 0 && ![self.fwField.stringValue isEqualToString:fwPath]) {
        self.fwField.stringValue = fwPath;
        [self markDirty];
      }
      if (self.varsField.stringValue.length == 0) {
        self.varsField.stringValue = @"vars.fd";
        [self markDirty];
      }
    }
    return;
  }

  if ([ev isEqualToString:@"update_available"]) {
    if ([resp[@"update"] isKindOfClass:[NSDictionary class]]) {
      NSDictionary *u = resp[@"update"];
      if (json_bool(u, @"has_update", NO)) {
        self.availableUpdate = u;
        NSString *latest = json_str(u, @"latest_version", @"");
        self.updateBtn.title = [NSString stringWithFormat:@"Update v%@", latest];
        self.updateBtn.hidden = NO;
      }
    }
    return;
  }

  if ([ev isEqualToString:@"update_checked"]) {
    if (ok && [resp[@"update"] isKindOfClass:[NSDictionary class]]) {
      NSDictionary *u = resp[@"update"];
      if (json_bool(u, @"has_update", NO)) {
        self.availableUpdate = u;
        NSString *latest = json_str(u, @"latest_version", @"");
        self.updateBtn.title = [NSString stringWithFormat:@"Update v%@", latest];
        self.updateBtn.hidden = NO;
        [self showUpdateDialogForInfo:u];
      } else {
        self.availableUpdate = nil;
        self.updateBtn.hidden = YES;
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Visor is Up to Date";
        alert.informativeText = [NSString stringWithFormat:@"You are running the latest release (v%@).", json_str(u, @"current_version", @"")];
        [alert addButtonWithTitle:@"OK"];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
      }
    } else if (!ok) {
      NSAlert *alert = [[NSAlert alloc] init];
      alert.alertStyle = NSAlertStyleWarning;
      alert.messageText = @"Update Check Failed";
      alert.informativeText = msg.length > 0 ? msg : @"Could not reach GitHub Releases.";
      [alert addButtonWithTitle:@"OK"];
      [alert beginSheetModalForWindow:self.window completionHandler:nil];
    }
    return;
  }

  if ([ev isEqualToString:@"update_installed"]) {
    self.isInstallingUpdate = NO;
    self.updateBtn.enabled = YES;
    NSDictionary *u = [resp[@"update"] isKindOfClass:[NSDictionary class]] ? resp[@"update"] : self.availableUpdate;
    if (ok) {
      NSString *latest = json_str(u, @"latest_version", @"");
      NSString *kind = json_str(u, @"install_kind", @"");
      NSString *instPath = json_str(u, @"install_path", @"");
      self.availableUpdate = nil;
      self.updateBtn.hidden = YES;

      NSAlert *alert = [[NSAlert alloc] init];
      alert.messageText = [NSString stringWithFormat:@"Visor v%@ Installed", latest];
      if ([kind isEqualToString:@"app"]) {
        alert.informativeText = @"Visor has been verified and updated in place. Relaunch now to switch to the new version? (Any running VMs will stay open.)";
        [alert addButtonWithTitle:@"Relaunch Now"];
        [alert addButtonWithTitle:@"Later"];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
          if (self.hasUnsavedChanges) {
            NSAlert *savePrompt = [[NSAlert alloc] init];
            savePrompt.messageText = @"Unsaved VM Changes";
            savePrompt.informativeText = @"Save your current VM changes before relaunching?";
            [savePrompt addButtonWithTitle:@"Discard & Relaunch"];
            [savePrompt addButtonWithTitle:@"Cancel"];
            if ([savePrompt runModal] != NSAlertFirstButtonReturn) return;
          }
          self.hasUnsavedChanges = NO;
          [self sendRequest:@{@"action": @"relaunch_app", @"bundle_dir": instPath ?: @""}];
          [NSApp terminate:nil];
        }
      } else {
        alert.informativeText = msg.length > 0 ? msg : @"Visor has been updated.";
        [alert addButtonWithTitle:@"OK"];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
      }
    } else {
      if (u) {
        self.updateBtn.title = [NSString stringWithFormat:@"Update v%@", json_str(u, @"latest_version", @"")];
      }
      NSString *relUrl = json_str(u, @"release_url", @"");
      NSAlert *alert = [[NSAlert alloc] init];
      alert.alertStyle = NSAlertStyleWarning;
      alert.messageText = @"Update Failed";
      alert.informativeText = msg.length > 0 ? msg : @"Could not install update.";
      if (relUrl.length > 0) {
        [alert addButtonWithTitle:@"Open Release Page"];
        [alert addButtonWithTitle:@"OK"];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
          [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:relUrl]];
        }
      } else {
        [alert addButtonWithTitle:@"OK"];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
      }
    }
    return;
  }

  BOOL firstLoad = !self.hasLoadedInitialState;
  self.hasLoadedInitialState = YES;

  NSInteger selectIdx = -1;
  if (self.pendingSelectName.length > 0) {
    for (NSInteger i = 0; i < (NSInteger)vms.count; i++) {
      NSString *nm = json_str(vms[i][@"config"], @"name", @"");
      if ([nm isEqualToString:self.pendingSelectName]) {
        selectIdx = i;
        self.selectedBundleDir = json_str(vms[i], @"bundle_dir", @"");
        self.isCreatingNew = NO;
        break;
      }
    }
    self.pendingSelectName = @"";
  } else if (firstLoad && vms.count > 0) {
    selectIdx = 0;
    self.selectedBundleDir = json_str(vms[0], @"bundle_dir", @"");
    self.isCreatingNew = NO;
  } else if (!self.isCreatingNew && self.selectedBundleDir.length > 0) {
    for (NSInteger i = 0; i < (NSInteger)vms.count; i++) {
      if ([json_str(vms[i], @"bundle_dir", @"") isEqualToString:self.selectedBundleDir]) {
        selectIdx = i;
        break;
      }
    }
  } else if (!self.isCreatingNew && vms.count > 0) {
    selectIdx = 0;
    self.selectedBundleDir = json_str(vms[0], @"bundle_dir", @"");
  }

  self.suppressSelectionReload = YES;
  [self.tableView reloadData];
  if (selectIdx >= 0) {
    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)selectIdx] byExtendingSelection:NO];
  } else if (!self.isCreatingNew) {
    [self.tableView deselectAll:nil];
  }
  self.suppressSelectionReload = NO;

  if (firstLoad && vms.count == 0) {
    [self loadPresetIntoForm:@"linux-uefi" name:@"New Linux VM" clearBundle:YES];
  } else if (selectIdx >= 0 && (firstLoad || (ok && msg.length > 0 && ![msg hasPrefix:@"Started"] && ![msg hasPrefix:@"Sent"] && ![msg isEqualToString:@"VM stopped"]))) {
    NSDictionary *entry = vms[(NSUInteger)selectIdx];
    [self populateFormFromConfig:entry[@"config"] bundleDir:json_str(entry, @"bundle_dir", @"")];
  }
  [self updateButtonStates];

  if (ok && [msg hasPrefix:@"Saved"]) {
    [self setDirty:NO];
    if (self.pendingQuitAfterSave) {
      self.pendingQuitAfterSave = NO;
      [NSApp terminate:nil];
      return;
    }
    if (self.pendingStartAfterSave && self.selectedBundleDir.length > 0) {
      self.pendingStartAfterSave = NO;
      [self setStatus:@"Starting VM…" isError:NO];
      [self sendRequest:@{
        @"action": @"start",
        @"bundle_dir": self.selectedBundleDir,
      }];
    }
  } else if (!ok) {
    self.pendingQuitAfterSave = NO;
    self.pendingStartAfterSave = NO;
  }
}

// --- NSTableViewDataSource / Delegate ---

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
  (void)tableView;
  return (NSInteger)self.vms.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
  (void)tableColumn;
  if (row < 0 || row >= (NSInteger)self.vms.count) return nil;
  NSDictionary *entry = self.vms[(NSUInteger)row];
  NSDictionary *cfg = [entry[@"config"] isKindOfClass:[NSDictionary class]] ? entry[@"config"] : @{};
  BOOL running = json_bool(entry, @"running", NO);
  NSInteger pid = json_int(entry, @"pid", 0);
  NSString *name = json_str(cfg, @"name", @"VM");
  NSString *bm = [json_str(cfg, @"boot_mode", @"uefi") isEqualToString:@"linux"] ? @"Linux" : @"UEFI";
  NSInteger cpus = json_int(cfg, @"cpus", 4);
  NSInteger ram = json_int(cfg, @"ram_mb", 4096);

  NSTableCellView *cell = [tableView makeViewWithIdentifier:@"VmCell" owner:self];
  if (!cell) {
    cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 250, 48)];
    cell.identifier = @"VmCell";

    NSTextField *dot = make_label(@"●", NSMakeRect(8, 22, 16, 18), YES, [NSColor systemGrayColor]);
    dot.tag = 101;
    [cell addSubview:dot];

    NSTextField *title = make_label(@"", NSMakeRect(26, 22, 218, 18), YES, nil);
    title.tag = 102;
    [cell addSubview:title];

    NSTextField *sub = make_label(@"", NSMakeRect(26, 5, 218, 15), NO, [NSColor secondaryLabelColor]);
    sub.font = [NSFont systemFontOfSize:11];
    sub.tag = 103;
    [cell addSubview:sub];
  }

  NSTextField *dot = [cell viewWithTag:101];
  NSTextField *title = [cell viewWithTag:102];
  NSTextField *sub = [cell viewWithTag:103];

  dot.stringValue = running ? @"●" : @"○";
  dot.textColor = running ? [NSColor systemGreenColor] : [NSColor tertiaryLabelColor];
  title.stringValue = name;
  if (running && pid > 0) {
    sub.stringValue = [NSString stringWithFormat:@"Running (PID %ld) · %@ · %ld vCPU", (long)pid, bm, (long)cpus];
  } else if (running) {
    sub.stringValue = [NSString stringWithFormat:@"Running · %@ · %ld vCPU", bm, (long)cpus];
  } else {
    sub.stringValue = [NSString stringWithFormat:@"%@ · %ld vCPU · %ld MiB", bm, (long)cpus, (long)ram];
  }
  return cell;
}

- (BOOL)selectionShouldChangeInTableView:(NSTableView *)tableView {
  (void)tableView;
  if (self.suppressSelectionReload || !self.hasUnsavedChanges) return YES;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Unsaved Changes";
  alert.informativeText = @"Save your changes to the current VM before switching?";
  [alert addButtonWithTitle:@"Save Changes"];
  [alert addButtonWithTitle:@"Discard Changes"];
  [alert addButtonWithTitle:@"Cancel"];
  NSModalResponse r = [alert runModal];
  if (r == NSAlertFirstButtonReturn) {
    [self saveVM:nil];
    return NO;
  }
  if (r == NSAlertSecondButtonReturn) {
    [self setDirty:NO];
    return YES;
  }
  return NO;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
  (void)notification;
  if (self.suppressSelectionReload) return;
  NSInteger row = self.tableView.selectedRow;
  if (row >= 0 && row < (NSInteger)self.vms.count) {
    NSDictionary *entry = self.vms[(NSUInteger)row];
    self.isCreatingNew = NO;
    self.selectedBundleDir = json_str(entry, @"bundle_dir", @"");
    [self populateFormFromConfig:entry[@"config"] bundleDir:self.selectedBundleDir];
  }
  [self updateButtonStates];
}

// --- Application Lifecycle ---

- (void)startStdinReader {
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    char *line = NULL;
    size_t cap = 0;
    ssize_t len;
    while ((len = getline(&line, &cap, stdin)) >= 0) {
      if (len <= 0) continue;
      NSData *data = [NSData dataWithBytes:line length:(NSUInteger)len];
      NSError *err = nil;
      id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
      if (!err && [obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        dispatch_async(dispatch_get_main_queue(), ^{
          [self handleBackendResponse:dict];
        });
      }
    }
    free(line);
    dispatch_async(dispatch_get_main_queue(), ^{
      self.hasUnsavedChanges = NO;
      [NSApp terminate:nil];
    });
  });
}

static void manager_apply_app_icon(void) {
  NSString *exeDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
  NSArray<NSString *> *candidates = @[
    [[NSBundle mainBundle] pathForResource:@"Visor" ofType:@"icns"] ?: @"",
    [exeDir stringByAppendingPathComponent:@"../Resources/Visor.icns"],
    [exeDir stringByAppendingPathComponent:@"../ui/Visor.icns"],
  ];
  for (NSString *p in candidates) {
    if (p.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:p]) {
      NSImage *img = [[NSImage alloc] initWithContentsOfFile:p];
      if (img) {
        [NSApp setApplicationIconImage:img];
        return;
      }
    }
  }
}

static NSString *resolve_real_bundle_path(NSString *bundlePath) {
  if (!bundlePath || bundlePath.length == 0) return bundlePath;
  void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
  if (!sec) return bundlePath;
  typedef Boolean (*IsTranslocatedFn)(CFURLRef path, bool *isTranslocated, CFErrorRef *error);
  typedef CFURLRef (*CreateOriginalFn)(CFURLRef translocatedPath, CFErrorRef *error);
  IsTranslocatedFn isTransFn = (IsTranslocatedFn)dlsym(sec, "SecTranslocateIsTranslocatedURL");
  CreateOriginalFn origFn = (CreateOriginalFn)dlsym(sec, "SecTranslocateCreateOriginalPathForURL");
  if (!isTransFn || !origFn) return bundlePath;

  NSURL *url = [NSURL fileURLWithPath:bundlePath];
  bool isTrans = false;
  CFErrorRef err = NULL;
  Boolean ok = isTransFn((__bridge CFURLRef)url, &isTrans, &err);
  if (err) {
    CFRelease(err);
    err = NULL;
  }
  if (ok && isTrans) {
    CFURLRef origURL = origFn((__bridge CFURLRef)url, &err);
    if (err) {
      CFRelease(err);
      err = NULL;
    }
    if (origURL) {
      NSString *origPath = [(__bridge_transfer NSURL *)origURL path];
      if (origPath && origPath.length > 0) {
        return origPath;
      }
    }
  }
  return bundlePath;
}

- (void)promptMoveToApplicationsIfNeeded {
  NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
  if (!bundlePath || ![bundlePath hasSuffix:@".app"]) return;

  NSString *realBundlePath = resolve_real_bundle_path(bundlePath);
  NSString *standardizedReal = [realBundlePath stringByStandardizingPath];
  NSString *userApps = [[NSHomeDirectory() stringByAppendingPathComponent:@"Applications"] stringByStandardizingPath];
  if ([standardizedReal hasPrefix:@"/Applications/"] ||
      [standardizedReal hasPrefix:[userApps stringByAppendingString:@"/"]] ||
      [bundlePath hasPrefix:@"/Applications/"] ||
      [bundlePath hasPrefix:[userApps stringByAppendingString:@"/"]]) {
    return;
  }
  // Skip developer build outputs (e.g. ./build/Visor.app or ./build/release-v*/Visor.app).
  if ([standardizedReal containsString:@"/build/"] || [bundlePath containsString:@"/build/"]) {
    return;
  }

  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  if ([defaults boolForKey:@"VisorSkipMoveToApplications"]) {
    return;
  }

  BOOL isTranslocated = [bundlePath containsString:@"/AppTranslocation/"];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *destDir = [fm isWritableFileAtPath:@"/Applications"] ? @"/Applications" : userApps;
  NSString *destPath = [destDir stringByAppendingPathComponent:@"Visor.app"];
  BOOL destExists = [fm fileExistsAtPath:destPath];

  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Move to Applications folder?";
  if (destExists) {
    alert.informativeText = [NSString stringWithFormat:@"Visor is currently running outside your Applications folder%@. Moving it to %@ will replace the existing copy and enable automatic one-click updates.",
      isTranslocated ? @" (from Downloads / App Translocation)" : @"", destDir];
  } else {
    alert.informativeText = [NSString stringWithFormat:@"Visor is currently running outside your Applications folder%@. Moving it to %@ keeps your Downloads folder tidy and enables automatic one-click updates.",
      isTranslocated ? @" (from Downloads / App Translocation)" : @"", destDir];
  }
  [alert addButtonWithTitle:@"Move to Applications Folder"];
  [alert addButtonWithTitle:@"Do Not Move"];
  alert.showsSuppressionButton = YES;
  alert.suppressionButton.title = @"Do not ask again";

  NSModalResponse r = [alert runModal];
  if (alert.suppressionButton.state == NSControlStateValueOn) {
    [defaults setBool:YES forKey:@"VisorSkipMoveToApplications"];
    [defaults synchronize];
  }
  if (r != NSAlertFirstButtonReturn) {
    return;
  }

  NSError *err = nil;
  if (![fm fileExistsAtPath:destDir]) {
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:&err];
  }

  NSString *tmpPath = [destDir stringByAppendingPathComponent:[NSString stringWithFormat:@".Visor-move-%d.app", getpid()]];
  [fm removeItemAtPath:tmpPath error:nil];

  NSTask *ditto = [[NSTask alloc] init];
  ditto.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
  ditto.arguments = @[bundlePath, tmpPath];
  if (![ditto launchAndReturnError:&err]) {
    [self setStatus:@"Could not copy Visor.app to Applications." isError:YES];
    return;
  }
  [ditto waitUntilExit];
  if (ditto.terminationStatus != 0) {
    [fm removeItemAtPath:tmpPath error:nil];
    [self setStatus:@"Could not copy Visor.app to Applications (permission denied)." isError:YES];
    return;
  }

  // Verify the copied bundle's signature before swapping it into Applications.
  NSTask *verify = [[NSTask alloc] init];
  verify.executableURL = [NSURL fileURLWithPath:@"/usr/bin/codesign"];
  verify.arguments = @[@"--verify", @"--deep", @"--strict", tmpPath];
  if (![verify launchAndReturnError:&err]) {
    [fm removeItemAtPath:tmpPath error:nil];
    return;
  }
  [verify waitUntilExit];
  if (verify.terminationStatus != 0) {
    [fm removeItemAtPath:tmpPath error:nil];
    [self setStatus:@"Signature verification failed while moving Visor.app." isError:YES];
    return;
  }

  NSString *backupPath = [destDir stringByAppendingPathComponent:@".Visor-prev-backup.app"];
  [fm removeItemAtPath:backupPath error:nil];
  BOOL hadExisting = [fm fileExistsAtPath:destPath];
  if (hadExisting && ![fm moveItemAtPath:destPath toPath:backupPath error:&err]) {
    [fm removeItemAtPath:tmpPath error:nil];
    [self setStatus:[NSString stringWithFormat:@"Could not replace %@: %@", destPath, err.localizedDescription] isError:YES];
    return;
  }
  if (![fm moveItemAtPath:tmpPath toPath:destPath error:&err]) {
    if (hadExisting) {
      [fm moveItemAtPath:backupPath toPath:destPath error:nil];
    }
    [fm removeItemAtPath:tmpPath error:nil];
    [self setStatus:[NSString stringWithFormat:@"Could not move Visor.app to %@: %@", destDir, err.localizedDescription] isError:YES];
    return;
  }
  if (hadExisting) {
    [fm removeItemAtPath:backupPath error:nil];
  }

  NSString *standardizedDest = [destPath stringByStandardizingPath];
  if (![standardizedReal containsString:@"/AppTranslocation/"] &&
      ![standardizedReal isEqualToString:standardizedDest] &&
      [fm fileExistsAtPath:standardizedReal]) {
    [fm trashItemAtURL:[NSURL fileURLWithPath:standardizedReal] resultingItemURL:nil error:nil];
  }

  // Relaunch from /Applications/Visor.app and quit this instance.
  self.hasUnsavedChanges = NO;
  [self sendRequest:@{@"action": @"relaunch_app", @"bundle_dir": destPath}];
  [NSApp terminate:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  if (!self.activityToken) {
    self.activityToken = [[NSProcessInfo processInfo]
        beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                          reason:@"Managing Visor virtual machines"];
  }
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
  manager_apply_app_icon();
  [self buildMainMenu];
  [self buildWindow];
  [self.window makeKeyAndOrderFront:nil];
  [NSApp activateIgnoringOtherApps:YES];
  [self startStdinReader];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self promptMoveToApplicationsIfNeeded];
  });
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
  (void)sender;
  if (!self.hasUnsavedChanges) return YES;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = @"You Have Unsaved VM Changes";
  alert.informativeText = @"Do you want to save your changes before quitting Visor?";
  [alert addButtonWithTitle:@"Save & Quit"];
  [alert addButtonWithTitle:@"Quit Without Saving"];
  [alert addButtonWithTitle:@"Cancel"];
  NSModalResponse r = [alert runModal];
  if (r == NSAlertFirstButtonReturn) {
    self.pendingQuitAfterSave = YES;
    [self saveVM:nil];
    return NO;
  }
  if (r == NSAlertSecondButtonReturn) {
    [self setDirty:NO];
    return YES;
  }
  return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
  (void)sender;
  if (!self.hasUnsavedChanges) return NSTerminateNow;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleWarning;
  alert.messageText = @"You Have Unsaved VM Changes";
  alert.informativeText = @"Do you want to save your changes before quitting Visor?";
  [alert addButtonWithTitle:@"Save & Quit"];
  [alert addButtonWithTitle:@"Quit Without Saving"];
  [alert addButtonWithTitle:@"Cancel"];
  NSModalResponse r = [alert runModal];
  if (r == NSAlertFirstButtonReturn) {
    self.pendingQuitAfterSave = YES;
    [self saveVM:nil];
    return NSTerminateCancel;
  }
  if (r == NSAlertSecondButtonReturn) {
    [self setDirty:NO];
    return NSTerminateNow;
  }
  return NSTerminateCancel;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
  (void)sender;
  return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  if (self.activityToken) {
    [[NSProcessInfo processInfo] endActivity:self.activityToken];
    self.activityToken = nil;
  }
  [self sendRequest:@{@"action": @"quit"}];
}

@end

int visor_run_manager_app(const char *lib_dir) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    NSString *dir = lib_dir ? [NSString stringWithUTF8String:lib_dir] : @"";
    VisorManagerAppDelegate *del = [[VisorManagerAppDelegate alloc] initWithLibDir:dir];
    [NSApp setDelegate:del];
    [NSApp run];
  }
  return 0;
}
