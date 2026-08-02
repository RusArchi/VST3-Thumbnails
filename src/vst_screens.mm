#import <Cocoa/Cocoa.h>

#include <CoreFoundation/CoreFoundation.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <vector>

#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/plugprovider.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/vsttypes.h"

using Steinberg::FUnknown;
using Steinberg::IPtr;
using Steinberg::Vst::IComponentHandler;
using Steinberg::Vst::IEditController;
using Steinberg::Vst::ParamID;
using Steinberg::Vst::ParamValue;
using Steinberg::IPlugView;
using Steinberg::tresult;

namespace {

constexpr const char* kDefaultReasonDir = "reason";
constexpr const char* kDefaultCubaseDir = "cubase";

// Some plugins call chdir() while loading, which breaks CWD-relative output paths.
// Captured once at startup, before any plugin binary is loaded.
static std::string gOutputBaseDir = ".";

struct ImageSize
{
	int width {0};
	int height {0};

	bool isValid () const { return width > 0 && height > 0; }
};

// Reason 12 expects fixed thumbnail sizes, otherwise the UI thumbnail layout breaks.
constexpr ImageSize kReasonBrowserThumbSize {130, 85};
constexpr ImageSize kReasonDeviceThumbSize {158, 104};

struct ShootOptions
{
	std::string match; // case-insensitive substring match on class name
	std::vector<std::string> modules; // if empty -> scan defaults
	size_t limit {SIZE_MAX};
	double openDelaySeconds {2.0};
	ImageSize reasonBrowserSize {kReasonBrowserThumbSize};
	ImageSize reasonDeviceSize {kReasonDeviceThumbSize};
	ImageSize cubaseSize {};
	double workerTimeoutSeconds {120.0};
	bool skipExisting {false};
	bool verbose {false};
};

struct PluginClass
{
	std::string modulePath; // .vst3 bundle path
	std::string cidHex; // 32 hex chars uppercase (VST3 UID)
	std::string name; // class name
};

static void printUsage ()
{
	std::fprintf (stderr,
	              "Usage:\n"
	              "  vst_screens list [--match <text>] [--module <path>] [--limit <n>]\n"
	              "  vst_screens shoot [--match <text>] [--module <path>] [--limit <n>] [--delay <sec>] [--timeout <sec>] [--skip-existing]\n"
	              "                  [--size <WxH>] [--reason-browser-size <WxH>] [--reason-device-size "
	              "<WxH>] [--cubase-size <WxH>] [--verbose]\n"
	              "\n"
	              "Notes:\n"
	              "  - Scans macOS default VST3 dirs and reads CID+name from VST3 factory.\n"
	              "  - Writes screenshots into ./%s and ./%s\n"
	              "  - Reason thumbnails default to %dx%d (browser) and %dx%d (device)\n"
	              "  - --size sets both Reason sizes\n",
	              kDefaultReasonDir, kDefaultCubaseDir, kReasonBrowserThumbSize.width,
	              kReasonBrowserThumbSize.height, kReasonDeviceThumbSize.width,
	              kReasonDeviceThumbSize.height);
}

static std::string exePath ()
{
	uint32_t size = 0;
	_NSGetExecutablePath (nullptr, &size);
	std::vector<char> buf (size + 1);
	if (_NSGetExecutablePath (buf.data (), &size) != 0)
		return {};
	char resolved[PATH_MAX] {};
	if (!realpath (buf.data (), resolved))
		return buf.data ();
	return resolved;
}

static std::string toLowerAscii (std::string s)
{
	for (auto& c : s)
		c = static_cast<char> (std::tolower (static_cast<unsigned char> (c)));
	return s;
}

static bool containsInsensitive (const std::string& haystack, const std::string& needle)
{
	if (needle.empty ())
		return true;
	return toLowerAscii (haystack).find (toLowerAscii (needle)) != std::string::npos;
}

static std::string sanitizeFilename (std::string s)
{
	for (auto& c : s)
	{
		if (c == '/' || c == ':' || c == '\\')
			c = '-';
	}
	// collapse whitespace
	std::string out;
	out.reserve (s.size ());
	bool lastSpace = false;
	for (const auto ch : s)
	{
		if (std::isspace (static_cast<unsigned char> (ch)))
		{
			if (!lastSpace)
				out.push_back (' ');
			lastSpace = true;
			continue;
		}
		lastSpace = false;
		out.push_back (ch);
	}
	while (!out.empty () && out.back () == ' ')
		out.pop_back ();
	while (!out.empty () && out.front () == ' ')
		out.erase (out.begin ());
	return out;
}

static std::optional<ImageSize> parseSize (const std::string& s)
{
	auto pos = s.find ('x');
	if (pos == std::string::npos)
		pos = s.find ('X');
	if (pos == std::string::npos)
		return std::nullopt;
	const auto wStr = s.substr (0, pos);
	const auto hStr = s.substr (pos + 1);
	char* end1 = nullptr;
	char* end2 = nullptr;
	const auto w = std::strtol (wStr.c_str (), &end1, 10);
	const auto h = std::strtol (hStr.c_str (), &end2, 10);
	if (!end1 || *end1 != 0 || !end2 || *end2 != 0)
		return std::nullopt;
	if (w <= 0 || h <= 0)
		return std::nullopt;
	return ImageSize {static_cast<int> (w), static_cast<int> (h)};
}

static NSArray<NSNumber*>* copyExecutableArchitecturesForBundlePath (NSString* bundlePath)
{
	if (!bundlePath)
		return nil;
	auto url = (__bridge CFURLRef) [NSURL fileURLWithPath:bundlePath];
	auto archs = CFBundleCopyExecutableArchitecturesForURL (url);
	if (!archs)
		return nil;
	return (__bridge_transfer NSArray<NSNumber*>*) archs;
}

static bool supportsArch (NSArray<NSNumber*>* archs, int archConst)
{
	for (NSNumber* num in archs)
	{
		if (num.intValue == archConst)
			return true;
	}
	return false;
}

static std::vector<std::string> makeWorkerCommand (const std::string& modulePath)
{
	@autoreleasepool
	{
		auto* nsPath = [NSString stringWithUTF8String:modulePath.c_str ()];
		auto archs = copyExecutableArchitecturesForBundlePath (nsPath);
		const bool hasArm64 = supportsArch (archs, kCFBundleExecutableArchitectureARM64);
		const bool hasX86_64 = supportsArch (archs, kCFBundleExecutableArchitectureX86_64);

		const auto self = exePath ();
		if (self.empty ())
			return {};

		// Prefer native ARM64 when present; fall back to x86_64 (Rosetta) when needed.
		if (hasArm64)
			return {"/usr/bin/arch", "-arm64", self};
		if (hasX86_64)
			return {"/usr/bin/arch", "-x86_64", self};
		return {self};
	}
}

struct RunResult
{
	int exitCode {-1};
	bool timedOut {false};
};

static RunResult runAndCaptureStdout (const std::vector<std::string>& argv, std::string& out,
                                      double timeoutSeconds)
{
	out.clear ();
	if (argv.empty ())
		return {};

	int pipefd[2] = {-1, -1};
	if (pipe (pipefd) != 0)
		return {};

	posix_spawn_file_actions_t actions;
	posix_spawn_file_actions_init (&actions);
	posix_spawn_file_actions_adddup2 (&actions, pipefd[1], STDOUT_FILENO);
	posix_spawn_file_actions_addclose (&actions, pipefd[0]);

	std::vector<char*> cargv;
	cargv.reserve (argv.size () + 1);
	for (const auto& s : argv)
		cargv.push_back (const_cast<char*> (s.c_str ()));
	cargv.push_back (nullptr);

	pid_t pid = 0;
	int spawnErr = posix_spawn (&pid, cargv[0], &actions, nullptr, cargv.data (), *_NSGetEnviron ());

	posix_spawn_file_actions_destroy (&actions);
	close (pipefd[1]);

	if (spawnErr != 0)
	{
		close (pipefd[0]);
		return {};
	}

	// Make stdout pipe non-blocking so we can enforce timeouts even if the child is silent.
	const int flags = fcntl (pipefd[0], F_GETFL, 0);
	if (flags != -1)
		fcntl (pipefd[0], F_SETFL, flags | O_NONBLOCK);

	RunResult result;
	const auto start = std::chrono::steady_clock::now ();
	const auto deadline =
	    start +
	    std::chrono::milliseconds (static_cast<int64_t> (std::max (0.0, timeoutSeconds) * 1000.0));
	bool pipeOpen = true;
	bool termSent = false;
	bool killSent = false;
	std::chrono::steady_clock::time_point termSentAt {};

	auto reap = [&] (int& statusOut) -> bool {
		int status = 0;
		const pid_t r = waitpid (pid, &status, WNOHANG);
		if (r == pid)
		{
			statusOut = status;
			return true;
		}
		if (r == -1 && errno == ECHILD)
		{
			statusOut = 0;
			return true;
		}
		return false;
	};

	auto drainPipe = [&] () {
		char buf[8192];
		for (;;)
		{
			const ssize_t n = read (pipefd[0], buf, sizeof (buf));
			if (n > 0)
			{
				out.append (buf, static_cast<size_t> (n));
				continue;
			}
			if (n == 0)
			{
				pipeOpen = false;
				close (pipefd[0]);
				return;
			}
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				return;
			pipeOpen = false;
			close (pipefd[0]);
			return;
		}
	};

	int status = 0;
	bool exited = false;
	while (!exited)
	{
		drainPipe ();
		exited = exited || reap (status);

		if (!exited && timeoutSeconds > 0)
		{
			const auto now = std::chrono::steady_clock::now ();
			if (!exited && now >= deadline)
			{
				result.timedOut = true;
				if (!termSent)
				{
					kill (pid, SIGTERM);
					termSent = true;
					termSentAt = now;
				}
				else if (!killSent && now - termSentAt > std::chrono::seconds (1))
				{
					kill (pid, SIGKILL);
					killSent = true;
				}
			}
		}

		// Avoid busy loop.
		if (!exited && pipeOpen)
		{
			pollfd pfd {};
			pfd.fd = pipefd[0];
			pfd.events = POLLIN | POLLHUP | POLLERR;

			int timeoutMs = 50;
			if (timeoutSeconds > 0)
			{
				const auto now = std::chrono::steady_clock::now ();
				const auto remaining =
				    std::chrono::duration_cast<std::chrono::milliseconds> (deadline - now).count ();
				if (remaining <= 0)
					timeoutMs = 0;
				else
					timeoutMs = static_cast<int> (std::min<int64_t> (remaining, 50));
			}
			poll (&pfd, 1, timeoutMs);
		}
		else if (!exited)
		{
			usleep (50000);
		}
	}

	// Drain any buffered output and close the pipe (child may have spawned helpers which would
	// keep the pipe open otherwise).
	if (pipeOpen)
	{
		drainPipe ();
		if (pipeOpen)
		{
			pipeOpen = false;
			close (pipefd[0]);
		}
	}

	if (WIFEXITED (status))
		result.exitCode = WEXITSTATUS (status);
	else if (WIFSIGNALED (status))
		result.exitCode = 128 + WTERMSIG (status);
	else
		result.exitCode = -1;

	return result;
}

static void jsonPrint (id obj)
{
	NSError* err = nil;
	NSData* data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
	if (!data)
	{
		std::fprintf (stderr, "JSON serialize failed: %s\n", err.localizedDescription.UTF8String);
		return;
	}
	std::fwrite (data.bytes, 1, data.length, stdout);
	std::fputc ('\n', stdout);
}

static std::optional<NSDictionary*> jsonParseDictionary (const std::string& s)
{
	NSData* data = [NSData dataWithBytes:s.data () length:s.size ()];
	NSError* err = nil;
	id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
	if (!obj || ![obj isKindOfClass:[NSDictionary class]])
		return std::nullopt;
	return (NSDictionary*) obj;
}

static void pumpRunLoopForSeconds (double seconds)
{
	NSApplication* app = [NSApplication sharedApplication];
	auto end = [NSDate dateWithTimeIntervalSinceNow:seconds];
	while ([end timeIntervalSinceNow] > 0)
	{
		@autoreleasepool
		{
			NSEvent* event = [app nextEventMatchingMask:NSEventMaskAny
			                                  untilDate:end
			                                     inMode:NSDefaultRunLoopMode
			                                    dequeue:YES];
			if (event)
				[app sendEvent:event];
			[app updateWindows];
		}
	}
}

static void pumpRunLoopStep (double seconds)
{
	NSApplication* app = [NSApplication sharedApplication];
	auto until = [NSDate dateWithTimeIntervalSinceNow:seconds];
	@autoreleasepool
	{
		NSEvent* event = [app nextEventMatchingMask:NSEventMaskAny
		                                  untilDate:until
		                                     inMode:NSDefaultRunLoopMode
		                                    dequeue:YES];
		if (event)
			[app sendEvent:event];
		[app updateWindows];
	}
}

static std::optional<ImageSize> tryGetViewSize (IPlugView* view)
{
	if (!view)
		return std::nullopt;
	Steinberg::ViewRect rect;
	if (view->getSize (&rect) != Steinberg::kResultTrue)
		return std::nullopt;
	if (rect.getWidth () <= 0 || rect.getHeight () <= 0)
		return std::nullopt;
	return ImageSize {rect.getWidth (), rect.getHeight ()};
}

static void resizeWindowTo (NSWindow* window, ImageSize size)
{
	if (!window || !size.isValid ())
		return;
	[window setContentSize:NSMakeSize (size.width, size.height)];
}

static void callViewOnSize (IPlugView* view, ImageSize size)
{
	if (!view || !size.isValid ())
		return;
	auto rect = Steinberg::ViewRect (0, 0, size.width, size.height);
	view->onSize (&rect);
}

static void waitForEditorToStabilize (IPlugView* view, NSWindow* window, double seconds)
{
	if (!view || !window || seconds <= 0)
	{
		pumpRunLoopForSeconds (seconds);
		return;
	}

	auto end = [NSDate dateWithTimeIntervalSinceNow:seconds];
	ImageSize lastWindowSize {
	    static_cast<int> (std::lround (window.contentView.frame.size.width)),
	    static_cast<int> (std::lround (window.contentView.frame.size.height)),
	};

	while ([end timeIntervalSinceNow] > 0)
	{
		pumpRunLoopStep (0.05);

		// Prefer the plug-in reported view size when available.
		if (auto viewSize = tryGetViewSize (view))
		{
			const auto currentWindowSize = ImageSize {
			    static_cast<int> (std::lround (window.contentView.frame.size.width)),
			    static_cast<int> (std::lround (window.contentView.frame.size.height)),
			};
			if (currentWindowSize.width != viewSize->width || currentWindowSize.height != viewSize->height)
			{
				resizeWindowTo (window, *viewSize);
				callViewOnSize (view, *viewSize);
				lastWindowSize = *viewSize;
				continue;
			}
		}

		// If the plug-in resized the window via IPlugFrame::resizeView, ensure onSize is called.
		const auto newWindowSize = ImageSize {
		    static_cast<int> (std::lround (window.contentView.frame.size.width)),
		    static_cast<int> (std::lround (window.contentView.frame.size.height)),
		};
		if (newWindowSize.width != lastWindowSize.width || newWindowSize.height != lastWindowSize.height)
		{
			callViewOnSize (view, newWindowSize);
			lastWindowSize = newWindowSize;
		}
	}
}

static CGImageRef captureWindowImage (NSWindow* window)
{
	if (!window)
		return nullptr;
	const auto windowId = static_cast<CGWindowID> (window.windowNumber);

	// macOS 15 SDK marks CGWindowListCreateImage as unavailable; call it dynamically if present.
	using CGWindowListCreateImageFunc =
	    CGImageRef (*) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption);
	void* handle =
	    dlopen ("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
	if (handle)
	{
		auto func = reinterpret_cast<CGWindowListCreateImageFunc> (
		    dlsym (handle, "CGWindowListCreateImage"));
		if (func)
		{
			CGImageRef img = func (CGRectNull, kCGWindowListOptionIncludingWindow, windowId,
			                       kCGWindowImageBoundsIgnoreFraming);
			dlclose (handle);
			if (img)
				return img;
		}
		dlclose (handle);
	}

	// Fallback: cache view drawing into a bitmap (may not capture GPU/layer-backed content).
	NSView* contentView = window.contentView;
	if (!contentView)
		return nullptr;
	const auto bounds = contentView.bounds;
	NSBitmapImageRep* rep = [contentView bitmapImageRepForCachingDisplayInRect:bounds];
	if (!rep)
		return nullptr;
	[contentView cacheDisplayInRect:bounds toBitmapImageRep:rep];
	if (!rep.CGImage)
		return nullptr;
	return CGImageRetain (rep.CGImage);
}

static bool writePng (CGImageRef image, NSString* path)
{
	if (!image || !path)
		return false;
	auto rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
	if (!rep)
		return false;
	NSData* data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@ {}];
	if (!data)
		return false;
	NSError* err = nil;
	if (![data writeToFile:path options:NSDataWritingAtomic error:&err])
	{
		std::fprintf (stderr, "Failed to write PNG: %s\n", err.localizedDescription.UTF8String);
		return false;
	}
	return true;
}

static CGImageRef scaleToFit (CGImageRef image, ImageSize target)
{
	if (!image || !target.isValid ())
		return nullptr;
	const auto srcW = static_cast<int> (CGImageGetWidth (image));
	const auto srcH = static_cast<int> (CGImageGetHeight (image));
	if (srcW <= 0 || srcH <= 0)
		return nullptr;
	if (srcW == target.width && srcH == target.height)
		return CGImageRetain (image);

	const double scale =
	    std::min (static_cast<double> (target.width) / static_cast<double> (srcW),
	              static_cast<double> (target.height) / static_cast<double> (srcH));
	const int dstW = std::max (1, static_cast<int> (std::lround (srcW * scale)));
	const int dstH = std::max (1, static_cast<int> (std::lround (srcH * scale)));
	const int offX = (target.width - dstW) / 2;
	const int offY = (target.height - dstH) / 2;

	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB ();
	if (!cs)
		return nullptr;
	CGContextRef ctx = CGBitmapContextCreate (nullptr, target.width, target.height, 8,
	                                          target.width * 4, cs,
	                                          kCGImageAlphaPremultipliedLast);
	CGColorSpaceRelease (cs);
	if (!ctx)
		return nullptr;

	CGContextClearRect (ctx, CGRectMake (0, 0, target.width, target.height));
	CGContextSetInterpolationQuality (ctx, kCGInterpolationHigh);
	CGContextDrawImage (ctx, CGRectMake (offX, offY, dstW, dstH), image);

	CGImageRef out = CGBitmapContextCreateImage (ctx);
	CGContextRelease (ctx);
	return out;
}

// Minimal component handler: enough for most editors to open.
class ComponentHandler final : public IComponentHandler
{
public:
	tresult PLUGIN_API beginEdit (ParamID /*id*/) override { return Steinberg::kNotImplemented; }
	tresult PLUGIN_API performEdit (ParamID /*id*/, ParamValue /*valueNormalized*/) override
	{
		return Steinberg::kNotImplemented;
	}
	tresult PLUGIN_API endEdit (ParamID /*id*/) override { return Steinberg::kNotImplemented; }
	tresult PLUGIN_API restartComponent (Steinberg::int32 /*flags*/) override
	{
		return Steinberg::kNotImplemented;
	}

private:
	tresult PLUGIN_API queryInterface (const Steinberg::TUID /*_iid*/, void** /*obj*/) override
	{
		return Steinberg::kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1000; }
	uint32 PLUGIN_API release () override { return 1000; }
};

static ComponentHandler gComponentHandler;

class PlugFrame final : public Steinberg::IPlugFrame
{
public:
	explicit PlugFrame (NSWindow* window) : window (window) {}

	tresult PLUGIN_API resizeView (IPlugView* view, Steinberg::ViewRect* newSize) override
	{
		if (!window || !newSize)
			return Steinberg::kInvalidArgument;
		if (inResize)
			return Steinberg::kResultFalse;
		if (!view)
			return Steinberg::kInvalidArgument;
		const auto w = newSize->getWidth ();
		const auto h = newSize->getHeight ();
		if (w <= 0 || h <= 0)
			return Steinberg::kInvalidArgument;

		// If the view already reports this size, just accept.
		if (auto current = tryGetViewSize (view))
		{
			if (current->width == w && current->height == h)
				return Steinberg::kResultTrue;
		}

		inResize = true;
		[window setContentSize:NSMakeSize (w, h)];
		inResize = false;

		// Spec: host must call view->onSize after honoring resizeView.
		if (auto after = tryGetViewSize (view))
		{
			if (after->width != w || after->height != h)
				view->onSize (newSize);
		}
		else
		{
			view->onSize (newSize);
		}
		return Steinberg::kResultTrue;
	}

private:
	tresult PLUGIN_API queryInterface (const Steinberg::TUID _iid, void** obj) override
	{
		if (Steinberg::FUnknownPrivate::iidEqual (_iid, Steinberg::IPlugFrame::iid) ||
		    Steinberg::FUnknownPrivate::iidEqual (_iid, Steinberg::FUnknown::iid))
		{
			*obj = this;
			addRef ();
			return Steinberg::kResultTrue;
		}
		*obj = nullptr;
		return Steinberg::kNoInterface;
	}
	uint32 PLUGIN_API addRef () override { return 1000; }
	uint32 PLUGIN_API release () override { return 1000; }

	__weak NSWindow* window;
	bool inResize {false};
};

static void ensureDirs ()
{
	std::filesystem::create_directories (gOutputBaseDir + "/" + kDefaultReasonDir);
	std::filesystem::create_directories (gOutputBaseDir + "/" + kDefaultCubaseDir);
}

static NSString* reasonBrowserPath (const PluginClass& pc)
{
	const auto safeName = sanitizeFilename (pc.name);
	return [NSString stringWithFormat:@"%s/%s/vst3.%s.%s_browser.png", gOutputBaseDir.c_str (),
	                                  kDefaultReasonDir, pc.cidHex.c_str (), safeName.c_str ()];
}

static NSString* reasonDevicePath (const PluginClass& pc)
{
	const auto safeName = sanitizeFilename (pc.name);
	return [NSString stringWithFormat:@"%s/%s/vst3.%s.%s_device.png", gOutputBaseDir.c_str (),
	                                  kDefaultReasonDir, pc.cidHex.c_str (), safeName.c_str ()];
}

static NSString* cubasePath (const PluginClass& pc)
{
	return [NSString stringWithFormat:@"%s/%s/%s.png", gOutputBaseDir.c_str (), kDefaultCubaseDir,
	                                  pc.cidHex.c_str ()];
}

static int scanWorker (const std::string& modulePath, unsigned timeoutSeconds)
{
	alarm (timeoutSeconds);

	std::string error;
	auto module = VST3::Hosting::Module::create (modulePath, error);
	if (!module)
	{
		std::fputs ("__VST_SCREENS_JSON__\n", stdout);
		jsonPrint (@{
			@"module": [NSString stringWithUTF8String:modulePath.c_str ()],
			@"error": [NSString stringWithUTF8String:error.c_str ()],
			@"classes": @[],
		});
		std::fputs ("__VST_SCREENS_JSON_END__\n", stdout);
		return 2;
	}

	auto factory = module->getFactory ();
	NSMutableArray* classes = [NSMutableArray array];
	for (auto& ci : factory.classInfos ())
	{
		if (ci.category () != kVstAudioEffectClass)
			continue;
		[classes addObject:@{
			@"cid": [NSString stringWithUTF8String:ci.ID ().toString ().c_str ()],
			@"name": [NSString stringWithUTF8String:ci.name ().c_str ()],
			@"vendor": [NSString stringWithUTF8String:ci.vendor ().c_str ()],
			@"subCategories": [NSString stringWithUTF8String:ci.subCategoriesString ().c_str ()],
		}];
	}

	std::fputs ("__VST_SCREENS_JSON__\n", stdout);
	jsonPrint (@{
		@"module": [NSString stringWithUTF8String:modulePath.c_str ()],
		@"error": @"",
		@"classes": classes,
	});
	std::fputs ("__VST_SCREENS_JSON_END__\n", stdout);
	return 0;
}

static int renderWorker (const PluginClass& pc, const ShootOptions& opt, unsigned timeoutSeconds)
{
	alarm (timeoutSeconds);

	ensureDirs ();

	NSApplication* app = [NSApplication sharedApplication];
	[app setActivationPolicy:NSApplicationActivationPolicyAccessory];
	[app finishLaunching];

	std::string error;
	auto module = VST3::Hosting::Module::create (pc.modulePath, error);
	if (!module)
	{
		std::fprintf (stderr, "Load failed: %s (%s)\n", pc.modulePath.c_str (), error.c_str ());
		return 2;
	}

	auto factory = module->getFactory ();

	// Host context
	static Steinberg::Vst::HostApplication gHostApp;
	Steinberg::Vst::PluginContextFactory::instance ().setPluginContext (&gHostApp);
	factory.setHostContext (&gHostApp);

	std::optional<VST3::Hosting::ClassInfo> classInfo;
	for (auto& ci : factory.classInfos ())
	{
		if (ci.category () != kVstAudioEffectClass)
			continue;
		if (ci.ID ().toString () == pc.cidHex)
		{
			classInfo = ci;
			break;
		}
	}
	if (!classInfo)
	{
		std::fprintf (stderr, "CID not found in module: %s (%s)\n", pc.modulePath.c_str (),
		              pc.cidHex.c_str ());
		return 3;
	}

	Steinberg::Vst::PlugProvider provider (factory, *classInfo, true);
	if (!provider.initialize ())
	{
		std::fprintf (stderr, "Plugin init failed: %s (%s)\n", pc.name.c_str (), pc.cidHex.c_str ());
		return 4;
	}

	auto controller = provider.getControllerPtr ();
	if (!controller)
	{
		std::fprintf (stderr, "No controller: %s (%s)\n", pc.name.c_str (), pc.cidHex.c_str ());
		return 5;
	}
	controller->setComponentHandler (&gComponentHandler);

	IPtr<IPlugView> view =
	    Steinberg::owned (controller->createView (Steinberg::Vst::ViewType::kEditor));
	if (!view)
	{
		std::fprintf (stderr, "No editor view: %s (%s)\n", pc.name.c_str (), pc.cidHex.c_str ());
		return 6;
	}

	// Some plug-ins only report a valid size after the view is attached.
	ImageSize initialSize {1024, 768};
	if (auto s = tryGetViewSize (view))
		initialSize = *s;

	NSWindow* window =
	    [[NSWindow alloc] initWithContentRect:NSMakeRect (100, 100, initialSize.width,
	                                                     initialSize.height)
	                                styleMask:NSWindowStyleMaskBorderless
	                                  backing:NSBackingStoreBuffered
	                                    defer:NO];
	window.backgroundColor = [NSColor clearColor];
	window.opaque = NO;
	window.hasShadow = NO;
	[window setLevel:NSFloatingWindowLevel];
	[window orderFrontRegardless];

	PlugFrame frame (window);
	view->setFrame (&frame);
	auto attachRes = view->attached ((__bridge void*) window.contentView, Steinberg::kPlatformTypeNSView);
	if (attachRes != Steinberg::kResultTrue)
	{
		std::fprintf (stderr, "Attach failed: %s (%d)\n", pc.name.c_str (), attachRes);
		return 8;
	}

	if (auto s = tryGetViewSize (view))
	{
		resizeWindowTo (window, *s);
		callViewOnSize (view, *s);
	}
	else
	{
		callViewOnSize (view, initialSize);
	}

	waitForEditorToStabilize (view, window, opt.openDelaySeconds);
	[window.contentView displayIfNeeded];
	[window displayIfNeeded];
	pumpRunLoopStep (0.05);

	CGImageRef raw = captureWindowImage (window);
	if (!raw)
	{
		std::fprintf (stderr, "Capture failed: %s\n", pc.name.c_str ());
		return 9;
	}

	auto writeOut = [&] (NSString* path, ImageSize target) -> bool {
		if (!target.isValid ())
			return writePng (raw, path);
		CGImageRef scaled = scaleToFit (raw, target);
		if (!scaled)
			return false;
		const bool ok = writePng (scaled, path);
		CGImageRelease (scaled);
		return ok;
	};

	const bool okReasonBrowser = writeOut (reasonBrowserPath (pc), opt.reasonBrowserSize);
	const bool okReasonDevice = writeOut (reasonDevicePath (pc), opt.reasonDeviceSize);
	const bool okCubase = writeOut (cubasePath (pc), opt.cubaseSize);

	CGImageRelease (raw);

	view->removed ();
	view->setFrame (nullptr);
	[window orderOut:nil];

	if (opt.verbose)
	{
		std::fprintf (stderr, "Saved:\n  %s\n  %s\n  %s\n",
		              reasonBrowserPath (pc).UTF8String, reasonDevicePath (pc).UTF8String,
		              cubasePath (pc).UTF8String);
	}

	return (okReasonBrowser && okReasonDevice && okCubase) ? 0 : 10;
}

static std::vector<std::string> modulePaths ()
{
	auto list = VST3::Hosting::Module::getModulePaths ();
	std::sort (list.begin (), list.end ());
	list.erase (std::unique (list.begin (), list.end ()), list.end ());
	return list;
}

static std::vector<PluginClass> collectPluginClasses (const ShootOptions& opt, size_t limit)
{
	std::vector<PluginClass> result;
	result.reserve (std::min (limit, static_cast<size_t> (128)));

	std::vector<std::string> paths;
	if (!opt.modules.empty ())
	{
		paths = opt.modules;
		std::sort (paths.begin (), paths.end ());
		paths.erase (std::unique (paths.begin (), paths.end ()), paths.end ());
	}
	else
	{
		paths = modulePaths ();
	}

	for (const auto& modulePath : paths)
	{
		auto cmd = makeWorkerCommand (modulePath);
		if (cmd.empty ())
			continue;
		cmd.push_back ("--scan-worker");
		cmd.push_back (modulePath);
		cmd.push_back ("--timeout");
		cmd.push_back ("10");

		std::string out;
		const auto rr = runAndCaptureStdout (cmd, out, 12.0);
		if (rr.exitCode != 0)
			continue;
		const auto marker = std::string ("__VST_SCREENS_JSON__");
		const auto markerEnd = std::string ("__VST_SCREENS_JSON_END__");
		const auto pos = out.rfind (marker);
		if (pos == std::string::npos)
			continue;
		auto jsonStart = pos + marker.size ();
		while (jsonStart < out.size () && (out[jsonStart] == '\r' || out[jsonStart] == '\n' ||
		                                   out[jsonStart] == ' ' || out[jsonStart] == '\t'))
		{
			jsonStart++;
		}
		const auto endPos = out.find (markerEnd, jsonStart);
		if (endPos == std::string::npos || endPos <= jsonStart)
			continue;
		const auto parsed = jsonParseDictionary (out.substr (jsonStart, endPos - jsonStart));
		if (!parsed)
			continue;
		auto dict = *parsed;
		id classes = dict[@"classes"];
		if (![classes isKindOfClass:[NSArray class]])
			continue;

		for (NSDictionary* entry in (NSArray*) classes)
		{
			id cid = entry[@"cid"];
			id name = entry[@"name"];
			if (![cid isKindOfClass:[NSString class]] || ![name isKindOfClass:[NSString class]])
				continue;
			PluginClass pc;
			pc.modulePath = modulePath;
			pc.cidHex = ((NSString*) cid).UTF8String;
			pc.name = ((NSString*) name).UTF8String;
			if (!containsInsensitive (pc.name, opt.match))
				continue;
			result.push_back (std::move (pc));
			if (result.size () >= limit)
				return result;
		}
	}
	return result;
}

static int listCmd (const ShootOptions& opt)
{
	auto classes = collectPluginClasses (opt, opt.limit);
	for (const auto& pc : classes)
		std::printf ("%s\t%s\t%s\n", pc.cidHex.c_str (), pc.name.c_str (), pc.modulePath.c_str ());
	return 0;
}

static int shootCmd (const ShootOptions& opt)
{
	const auto limit = opt.limit == 0 ? 0 : opt.limit;
	auto jobs = collectPluginClasses (opt, limit == 0 ? SIZE_MAX : limit);
	if (jobs.empty ())
	{
		std::fprintf (stderr, "No matching plugins found.\n");
		return 1;
	}

	int failures = 0;
	for (const auto& pc : jobs)
	{
		if (opt.skipExisting)
		{
			const auto rb = std::filesystem::path (reasonBrowserPath (pc).UTF8String);
			const auto rd = std::filesystem::path (reasonDevicePath (pc).UTF8String);
			const auto cu = std::filesystem::path (cubasePath (pc).UTF8String);
			if (std::filesystem::exists (rb) && std::filesystem::exists (rd) &&
			    std::filesystem::exists (cu))
			{
				if (opt.verbose)
					std::fprintf (stderr, "Skip existing: %s (%s)\n", pc.name.c_str (),
					              pc.cidHex.c_str ());
				continue;
			}
		}

		if (opt.verbose)
			std::fprintf (stderr, "Shooting: %s (%s)\n", pc.name.c_str (), pc.cidHex.c_str ());

		auto cmd = makeWorkerCommand (pc.modulePath);
		if (cmd.empty ())
			continue;
		cmd.push_back ("--render-worker");
		cmd.push_back (pc.modulePath);
		cmd.push_back (pc.cidHex);
		cmd.push_back (pc.name);
		cmd.push_back ("--timeout");
		cmd.push_back (std::to_string (opt.workerTimeoutSeconds));
		cmd.push_back ("--delay");
		cmd.push_back (std::to_string (opt.openDelaySeconds));
		if (opt.verbose)
			cmd.push_back ("--verbose");
		if (opt.reasonBrowserSize.isValid ())
		{
			cmd.push_back ("--reason-browser-size");
			cmd.push_back (std::to_string (opt.reasonBrowserSize.width) + "x" +
			              std::to_string (opt.reasonBrowserSize.height));
		}
		if (opt.reasonDeviceSize.isValid ())
		{
			cmd.push_back ("--reason-device-size");
			cmd.push_back (std::to_string (opt.reasonDeviceSize.width) + "x" +
			              std::to_string (opt.reasonDeviceSize.height));
		}
		if (opt.cubaseSize.isValid ())
		{
			cmd.push_back ("--cubase-size");
			cmd.push_back (std::to_string (opt.cubaseSize.width) + "x" +
			              std::to_string (opt.cubaseSize.height));
		}

		std::string out;
		const auto rr = runAndCaptureStdout (cmd, out, opt.workerTimeoutSeconds + 5.0);
		if (rr.timedOut)
		{
			failures++;
			std::fprintf (stderr, "Timeout: %s (%s) — continuing\n", pc.name.c_str (),
			              pc.cidHex.c_str ());
			continue;
		}
		if (rr.exitCode != 0)
		{
			failures++;
			if (opt.verbose && !out.empty ())
				std::fprintf (stderr, "%s\n", out.c_str ());
		}
	}
	return failures == 0 ? 0 : 2;
}

static std::optional<std::string> argValue (const std::vector<std::string>& args,
                                            size_t& i)
{
	if (i + 1 >= args.size ())
		return std::nullopt;
	i++;
	return args[i];
}

static int mainImpl (const std::vector<std::string>& args)
{
	if (args.size () < 2)
	{
		printUsage ();
		return 2;
	}

	// Hidden worker modes
	if (args[1] == "--scan-worker")
	{
		if (args.size () < 3)
			return 2;
		unsigned timeoutSec = 10;
		for (size_t i = 3; i + 1 < args.size (); i++)
		{
			if (args[i] == "--timeout")
				timeoutSec = static_cast<unsigned> (std::strtoul (args[i + 1].c_str (), nullptr, 10));
		}
		return scanWorker (args[2], timeoutSec);
	}
	if (args[1] == "--render-worker")
	{
		if (args.size () < 5)
			return 2;
		PluginClass pc;
		pc.modulePath = args[2];
		pc.cidHex = args[3];
		pc.name = args[4];
		ShootOptions opt;
		unsigned timeoutSec = 60;
		for (size_t i = 5; i < args.size (); i++)
		{
			if (args[i] == "--timeout")
			{
				if (auto v = argValue (args, i))
					timeoutSec = static_cast<unsigned> (std::strtoul (v->c_str (), nullptr, 10));
			}
			else if (args[i] == "--delay")
			{
				if (auto v = argValue (args, i))
					opt.openDelaySeconds = std::strtod (v->c_str (), nullptr);
			}
			else if (args[i] == "--reason-browser-size")
			{
				if (auto v = argValue (args, i))
				{
					if (auto s = parseSize (*v))
						opt.reasonBrowserSize = *s;
				}
			}
			else if (args[i] == "--reason-device-size")
			{
				if (auto v = argValue (args, i))
				{
					if (auto s = parseSize (*v))
						opt.reasonDeviceSize = *s;
				}
			}
			else if (args[i] == "--cubase-size")
			{
				if (auto v = argValue (args, i))
				{
					if (auto s = parseSize (*v))
						opt.cubaseSize = *s;
				}
			}
			else if (args[i] == "--verbose")
			{
				opt.verbose = true;
			}
		}
		return renderWorker (pc, opt, timeoutSec);
	}

	ShootOptions opt;
	const auto cmd = args[1];

	for (size_t i = 2; i < args.size (); i++)
	{
		if (args[i] == "--match")
		{
			if (auto v = argValue (args, i))
				opt.match = *v;
		}
		else if (args[i] == "--module")
		{
			if (auto v = argValue (args, i))
				opt.modules.push_back (*v);
		}
		else if (args[i] == "--limit")
		{
			if (auto v = argValue (args, i))
				opt.limit = static_cast<size_t> (std::strtoull (v->c_str (), nullptr, 10));
		}
		else if (args[i] == "--delay")
		{
			if (auto v = argValue (args, i))
				opt.openDelaySeconds = std::strtod (v->c_str (), nullptr);
		}
		else if (args[i] == "--timeout")
		{
			if (auto v = argValue (args, i))
				opt.workerTimeoutSeconds = std::strtod (v->c_str (), nullptr);
		}
		else if (args[i] == "--skip-existing")
		{
			opt.skipExisting = true;
		}
		else if (args[i] == "--size")
		{
			if (auto v = argValue (args, i))
			{
				if (auto s = parseSize (*v))
				{
					opt.reasonBrowserSize = *s;
					opt.reasonDeviceSize = *s;
				}
			}
		}
		else if (args[i] == "--reason-browser-size")
		{
			if (auto v = argValue (args, i))
			{
				if (auto s = parseSize (*v))
					opt.reasonBrowserSize = *s;
			}
		}
		else if (args[i] == "--reason-device-size")
		{
			if (auto v = argValue (args, i))
			{
				if (auto s = parseSize (*v))
					opt.reasonDeviceSize = *s;
			}
		}
		else if (args[i] == "--cubase-size")
		{
			if (auto v = argValue (args, i))
			{
				if (auto s = parseSize (*v))
					opt.cubaseSize = *s;
			}
		}
		else if (args[i] == "--verbose")
		{
			opt.verbose = true;
		}
		else
		{
			std::fprintf (stderr, "Unknown arg: %s\n", args[i].c_str ());
			return 2;
		}
	}

	if (cmd == "list")
		return listCmd (opt);
	if (cmd == "shoot")
		return shootCmd (opt);

	printUsage ();
	return 2;
}

} // namespace

int main (int argc, char* argv[])
{
	@autoreleasepool
	{
		std::error_code cwdErr;
		const auto cwd = std::filesystem::current_path (cwdErr);
		if (!cwdErr)
			gOutputBaseDir = cwd.string ();

		std::vector<std::string> args;
		args.reserve (static_cast<size_t> (argc));
		for (int i = 0; i < argc; i++)
			args.emplace_back (argv[i] ? argv[i] : "");
		return mainImpl (args);
	}
}
