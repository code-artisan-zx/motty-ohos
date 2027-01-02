//go:build linux && ohos

package main

/*
#include <stdint.h>
#include <stdlib.h>

void vivaLogInfo(const char *msg);
void vivaLogError(const char *msg);
void vivaSetLogSink(void *fn);
*/
import "C"

import (
	"bytes"
	"fmt"
	"os"
	"sync"
	"time"
	"unsafe"

	"github.com/vivaui/viva/ohoshost"
)

var (
	ohosErrMu   sync.Mutex
	ohosLastErr string
	ohosStarted bool
	ohosStartMu sync.Mutex
)

func ohosLogI(format string, args ...any) {
	s := fmt.Sprintf(format, args...)
	cs := C.CString(s)
	defer C.free(unsafe.Pointer(cs))
	C.vivaLogInfo(cs)
}

func ohosLogE(format string, args ...any) {
	s := fmt.Sprintf(format, args...)
	ohosErrMu.Lock()
	ohosLastErr = s
	ohosErrMu.Unlock()
	cs := C.CString(s)
	defer C.free(unsafe.Pointer(cs))
	C.vivaLogError(cs)
}

func init() {
	ohoshost.SetLogger(func(format string, args ...any) { ohosLogI(format, args...) })
}

// mottyMain runs the upstream motty entry point inside the ArkTS process.
func mottyMain() {
	// ArkTS 应用进程的 stderr 不会进 hilog；用管道接住 Go 的标准日志，
	// 逐行转发到平台的日志 sink（ohosLogI → hilog）。
	if r, w, err := os.Pipe(); err == nil {
		os.Stderr = w
		go func() {
			buf := make([]byte, 4096)
			var partial []byte
			for {
				n, readErr := r.Read(buf)
				if n > 0 {
					partial = append(partial, buf[:n]...)
					for {
						i := bytes.IndexByte(partial, '\n')
						if i < 0 {
							break
						}
						line := string(partial[:i])
						partial = partial[i+1:]
						if line != "" {
							ohosLogI("%s", line)
						}
					}
				}
				if readErr != nil {
					break
				}
			}
		}()
	}
	main()
}

//export vivaohosStart
func vivaohosStart(window C.uintptr_t, width C.int32_t, height C.int32_t) C.int32_t {
	ohosLogI("vivaohosStart(window=0x%x, %dx%d)", uint64(window), int32(width), int32(height))
	if window == 0 {
		ohosLogE("vivaohosStart: OHNativeWindow 为空")
		return C.int32_t(-1)
	}
	ohosStartMu.Lock()
	if ohosStarted {
		ohosStartMu.Unlock()
		return 0
	}
	ohosStarted = true
	ohosStartMu.Unlock()
	ohoshost.SetSurface(uintptr(window), int(width), int(height))
	go func() {
		defer func() {
			if r := recover(); r != nil {
				ohosLogE("motty 崩溃（panic）：%v", r)
			}
		}()
		ohosLogI("调用 mottyMain")
		if status, fields, err := ohoshost.CallHost("getDataDir"); err == nil && status == 0 && len(fields) > 0 && fields[0] != "" {
			base := fields[0]
			for _, sub := range []string{"", "/motty-native", "/runtime", "/tmp", "/config", "/cache"} {
				_ = os.MkdirAll(base+sub, 0o700)
			}
			os.Setenv("MOTTY_DATA_DIR", base+"/motty-native")
			os.Setenv("VIVA_OHOS_RUNTIME", base+"/runtime")
			os.Setenv("HOME", base)
			os.Setenv("XDG_CONFIG_HOME", base+"/config")
			os.Setenv("XDG_CACHE_HOME", base+"/cache")
			os.Setenv("TMPDIR", base+"/tmp")
			ohosLogI("数据目录：%s", base)
		} else {
			ohosLogI("getDataDir 失败：status=%d err=%v", status, err)
		}
		mottyMain()
		ohosLogI("mottyMain 返回")
	}()
	return 0
}

//export vivaohosStop
func vivaohosStop() C.int32_t {
	ohosLogI("vivaohosStop")
	ohoshost.Quit()
	return 0
}

//export vivaohosPointer
func vivaohosPointer(x C.int32_t, y C.int32_t, kind C.int32_t) {
	button := C.int32_t(1)
	if kind == 1 {
		button = 0
	}
	vivaohosPointerEx(C.double(x), C.double(y), kind, button, 0, 0, 0, C.double(x), C.double(y), 0)
}

//export vivaohosPointerEx
func vivaohosPointerEx(x C.double, y C.double, kind C.int32_t, button C.int32_t, device C.int32_t, mods C.int32_t, pointerID C.int32_t, screenX C.double, screenY C.double, windowID C.int32_t) {
	ohoshost.PointerEx(int(windowID), int(kind), int(button), int(device), float64(x), float64(y), float64(screenX), float64(screenY), uint8(mods), int32(pointerID))
}

//export vivaohosKey
func vivaohosKey(pressed C.int32_t, keyCode C.int32_t, mods C.int32_t, unicode C.int32_t, capsLock C.int32_t, numLock C.int32_t, scrollLock C.int32_t, windowID C.int32_t) {
	ohoshost.Key(int(windowID), pressed != 0, int32(keyCode), uint8(mods), int32(unicode), capsLock != 0, numLock != 0, scrollLock != 0)
}

//export vivaohosScroll
func vivaohosScroll(x C.double, y C.double, dx C.double, dy C.double, mods C.int32_t, precise C.int32_t, phase C.int32_t, windowID C.int32_t) {
	ohoshost.Scroll(int(windowID), float64(x), float64(y), float64(dx), float64(dy), uint8(mods), precise != 0, uint8(phase))
}

//export vivaohosResize
func vivaohosResize(width C.int32_t, height C.int32_t, windowID C.int32_t) {
	ohoshost.Resize(int(windowID), int(width), int(height))
}

//export vivaohosWindowSurface
func vivaohosWindowSurface(windowID C.int32_t, window C.uintptr_t, width C.int32_t, height C.int32_t) {
	ohoshost.WindowSurface(int(windowID), uintptr(window), int(width), int(height))
}

//export vivaohosWindowClosed
func vivaohosWindowClosed(windowID C.int32_t) {
	ohoshost.WindowClosed(int(windowID))
}

//export vivaohosTextInputMeta
func vivaohosTextInputMeta(windowID C.int32_t) *C.char {
	return C.CString(ohoshost.TextInputMeta(int(windowID)))
}

//export vivaohosTextInputValue
func vivaohosTextInputValue(windowID C.int32_t) *C.char {
	return C.CString(ohoshost.TextInputValue(int(windowID)))
}

//export vivaohosTextInputEvent
func vivaohosTextInputEvent(kind C.int32_t, value *C.char, selStart C.int32_t, selEnd C.int32_t, preview *C.char, previewOffset C.int32_t, windowID C.int32_t) {
	val := ""
	if value != nil {
		val = C.GoString(value)
	}
	pv := ""
	if preview != nil {
		pv = C.GoString(preview)
	}
	ohoshost.TextInputEvent(int(windowID), int(kind), val, int(selStart), int(selEnd), pv, int(previewOffset))
}

//export vivaohosStatusBarClick
func vivaohosStatusBarClick() { ohoshost.StatusBarClick() }

//export vivaohosStatusBarMenu
func vivaohosStatusBarMenu(code *C.char) {
	s := ""
	if code != nil {
		s = C.GoString(code)
	}
	ohoshost.StatusBarMenu(s)
}

//export vivaohosSetWindowActionSink
func vivaohosSetWindowActionSink(fn unsafe.Pointer) { ohoshost.SetWindowActionSink(fn) }

//export vivaohosSetMaximized
func vivaohosSetMaximized(maximized C.int32_t) { ohoshost.SetMaximized(maximized != 0) }

//export vivaohosSetMinimized
func vivaohosSetMinimized(minimized C.int32_t) { ohoshost.SetMinimized(minimized != 0) }

//export vivaohosSetScale
func vivaohosSetScale(scale C.double) { ohoshost.SetDisplayScale(float64(scale)) }

//export vivaohosSetHostCallSink
func vivaohosSetHostCallSink(fn unsafe.Pointer) { ohoshost.SetHostCallSink(fn) }

//export vivaohosSetAppearance
func vivaohosSetAppearance(dark C.int32_t) { ohoshost.SetAppearance(dark != 0) }

//export vivaohosSetLogSink
func vivaohosSetLogSink(fn unsafe.Pointer) { C.vivaSetLogSink(fn) }

//export vivaohosStats
func vivaohosStats() *C.char { return C.CString(ohoshost.DebugStats()) }

//export vivaohosLastError
func vivaohosLastError() *C.char {
	ohosErrMu.Lock()
	s := ohosLastErr
	ohosErrMu.Unlock()
	return C.CString(s)
}

//export vivaohosA11yCount
func vivaohosA11yCount() C.int32_t { return C.int32_t(ohoshost.A11yCount()) }

//export vivaohosA11yID
func vivaohosA11yID(index C.int32_t) C.uint64_t { return C.uint64_t(ohoshost.A11yID(int(index))) }

//export vivaohosA11yRole
func vivaohosA11yRole(index C.int32_t) C.int32_t { return C.int32_t(ohoshost.A11yRole(int(index))) }

//export vivaohosA11yFlags
func vivaohosA11yFlags(index C.int32_t) C.int32_t { return C.int32_t(ohoshost.A11yFlags(int(index))) }

//export vivaohosA11yX
func vivaohosA11yX(index C.int32_t) C.double { return C.double(ohoshost.A11yX(int(index))) }

//export vivaohosA11yY
func vivaohosA11yY(index C.int32_t) C.double { return C.double(ohoshost.A11yY(int(index))) }

//export vivaohosA11yWidth
func vivaohosA11yWidth(index C.int32_t) C.double { return C.double(ohoshost.A11yWidth(int(index))) }

//export vivaohosA11yHeight
func vivaohosA11yHeight(index C.int32_t) C.double { return C.double(ohoshost.A11yHeight(int(index))) }

//export vivaohosA11yText
func vivaohosA11yText(index C.int32_t, kind C.int32_t) *C.char {
	return C.CString(ohoshost.A11yText(int(index), int(kind)))
}

//export vivaohosA11yContainer
func vivaohosA11yContainer(index C.int32_t) C.int32_t {
	return C.int32_t(ohoshost.A11yContainer(int(index)))
}

//export vivaohosA11yIndexOfID
func vivaohosA11yIndexOfID(id C.uint64_t) C.int32_t {
	return C.int32_t(ohoshost.A11yIndexOfID(uint64(id)))
}

//export vivaohosA11yFindText
func vivaohosA11yFindText(text *C.char, start C.int32_t) C.int32_t {
	needle := ""
	if text != nil {
		needle = C.GoString(text)
	}
	return C.int32_t(ohoshost.A11yFindText(needle, int(start)))
}

//export vivaohosA11yFocusedIndex
func vivaohosA11yFocusedIndex() C.int32_t { return C.int32_t(ohoshost.A11yFocusedIndex()) }

//export vivaohosA11yNextFocus
func vivaohosA11yNextFocus(index C.int32_t, forward C.int32_t) C.int32_t {
	return C.int32_t(ohoshost.A11yNextFocus(int(index), forward != 0))
}

//export vivaohosA11yAction
func vivaohosA11yAction(nodeID C.uint64_t, action C.int32_t, number C.double, text *C.char, start C.int32_t, end C.int32_t) C.int32_t {
	value := ""
	if text != nil {
		value = C.GoString(text)
	}
	if ohoshost.A11yAction(uint64(nodeID), int(action), float64(number), value, int32(start), int32(end)) {
		return 1
	}
	return 0
}

var _ = time.Second
