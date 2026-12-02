// dbgeng-mi: Windows' debugger engine (dbgeng.dll, cdb's and WinDbg's) behind a small
// gdb/MI-like protocol on stdin and stdout, for the debug plugin's dbgeng backend (dbgeng.lua,
// which parses its output with mi.lua).
//
// Usage: dbgeng-mi [--engine DIR] [--symbol-path PATH] [--new-console] -- PROGRAM [ARGUMENTS...]
//
// --engine: the directory of the dbgeng.dll to use (with its dbghelp.dll, dbgmodel.dll and
// symsrv.dll), e.g. the Debugging Tools for Windows'; else Windows' own (System32).
//
// Commands, one per line: `[token]-command arguments...`, an argument being a word or a C string
// in quotes. Each gets one result, `[token]^done[,results]`, `[token]^running` (for those that
// resume the program) or `[token]^error,msg="..."`. Asynchronous output: `*running`, `*stopped`
// (reason "breakpoint-hit", "end-stepping-range", "function-finished", "exception-received",
// "interrupted" or "exited"), `~"..."` (the engine's output), `@"..."` (the program's, from its
// stdout and stderr, a pipe unless --new-console), `&"..."` (this program's messages).
//
// Threads are named by their system ids, frames by their index in the thread's stack (inline
// frames included), variables by references valid until the program runs again.
//
// The engine is used from this program's main thread only; another reads the commands, and
// breaks into the program (IDebugControl::SetInterrupt, which any thread may call) when one
// arrives while it runs: to pause it, or to carry out the command and let it go on.

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <initguid.h>
#include <dbgeng.h>
#include <DbgModel.h>
#include <DbgHelp.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using Microsoft::WRL::ComPtr;

// children of a variable listed at most (a big array's or container's)
static const size_t MAX_CHILDREN = 500;
// members shown in a struct's summary value, {a = 1, b = 2, ...}
static const size_t SUMMARY_MEMBERS = 8;
// step-ins out of skipped code in a row before stopping anyway
static const int MAX_SKIPS = 30;

//------------------------------------------------------------------------------ Strings

static std::string utf8(const wchar_t* w, int n = -1) {
  if (!w) return {};
  if (n < 0) n = (int)wcslen(w);
  if (n == 0) return {};
  int size = WideCharToMultiByte(CP_UTF8, 0, w, n, nullptr, 0, nullptr, nullptr);
  std::string s(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, w, n, s.data(), size, nullptr, nullptr);
  return s;
}
static std::string utf8(const std::wstring& w) { return utf8(w.c_str(), (int)w.size()); }

static std::wstring wide(const std::string& s) {
  if (s.empty()) return {};
  int size = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
  std::wstring w(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), w.data(), size);
  return w;
}

static std::string bstr(BSTR b) {
  std::string s = b ? utf8(b, (int)SysStringLen(b)) : std::string();
  SysFreeString(b);
  return s;
}

static std::string hex(ULONG64 v) {
  char buf[32];
  snprintf(buf, sizeof buf, "0x%016llx", (unsigned long long)v);
  return buf;
}

static std::string hresult(HRESULT hr) {
  char buf[64];
  snprintf(buf, sizeof buf, "error 0x%08lx", (unsigned long)hr);
  return buf;
}

// a C string, quoted
static std::string cstr(const std::string& s) {
  std::string out = "\"";
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 32 || c == 127) {
          char buf[8];
          snprintf(buf, sizeof buf, "\\%03o", c);
          out += buf;
        } else {
          out += (char)c;
        }
    }
  }
  return out + "\"";
}

static bool iequals(const std::wstring& a, const std::wstring& b) {
  return a.size() == b.size() && _wcsnicmp(a.c_str(), b.c_str(), a.size()) == 0;
}

// MI results: name=value pairs, a value being a string, a tuple {...} or a list [...]
struct Results {
  std::string s;
  Results& str(const char* name, const std::string& value) { sep(); s += name; s += '='; s += cstr(value); return *this; }
  Results& num(const char* name, long long value) { return str(name, std::to_string(value)); }
  Results& raw(const char* name, const std::string& value) { sep(); s += name; s += '='; s += value; return *this; }
  void sep() { if (!s.empty()) s += ','; }
  std::string tuple() const { return "{" + s + "}"; }
};

static std::string list(const std::vector<std::string>& items) {
  std::string s = "[";
  for (size_t i = 0; i < items.size(); i++) {
    if (i) s += ',';
    s += items[i];
  }
  return s + "]";
}

//------------------------------------------------------------------------------ Output

static HANDLE g_out;
static std::mutex g_out_lock;

static void emit(const std::string& line) {
  std::lock_guard<std::mutex> lock(g_out_lock);
  std::string data = line + "\n";
  const char* p = data.data();
  DWORD left = (DWORD)data.size(), written;
  while (left > 0 && WriteFile(g_out, p, left, &written, nullptr)) {
    p += written;
    left -= written;
  }
}

static void log(const std::string& text) { emit("&" + cstr(text + "\n")); }

//------------------------------------------------------------------------------ Commands

struct Command {
  std::string token, name, line;
  std::vector<std::string> args;

  // removes a flag, returning whether it was there
  bool flag(const char* f) {
    auto it = std::find(args.begin(), args.end(), f);
    if (it == args.end()) return false;
    args.erase(it);
    return true;
  }
  // removes an option and its value
  bool option(const char* name, std::string& value) {
    auto it = std::find(args.begin(), args.end(), name);
    if (it == args.end() || it + 1 == args.end()) return false;
    value = *(it + 1);
    args.erase(it, it + 2);
    return true;
  }
  bool option(const char* name, long long& value) {
    std::string s;
    if (!option(name, s)) return false;
    value = strtoll(s.c_str(), nullptr, 0);
    return true;
  }
};

static Command parse_command(const std::string& line) {
  Command cmd;
  cmd.line = line;
  size_t i = 0, n = line.size();
  while (i < n && isdigit((unsigned char)line[i])) i++;
  cmd.token = line.substr(0, i);
  while (i < n) {
    while (i < n && (line[i] == ' ' || line[i] == '\t')) i++;
    if (i >= n) break;
    std::string word;
    if (line[i] == '"') {
      i++;
      while (i < n && line[i] != '"') {
        char c = line[i++];
        if (c == '\\' && i < n) {
          char e = line[i++];
          switch (e) {
            case 'n': c = '\n'; break;
            case 't': c = '\t'; break;
            case 'r': c = '\r'; break;
            default:
              if (e >= '0' && e <= '7') {
                int v = e - '0', digits = 1;
                while (digits < 3 && i < n && line[i] >= '0' && line[i] <= '7') v = v * 8 + (line[i++] - '0'), digits++;
                c = (char)v;
              } else {
                c = e;
              }
          }
        }
        word += c;
      }
      i++;
    } else {
      while (i < n && line[i] != ' ' && line[i] != '\t') word += line[i++];
    }
    if (cmd.name.empty()) cmd.name = word; else cmd.args.push_back(word);
  }
  return cmd;
}

static void done(const Command& cmd, const Results& r = {}) {
  emit(cmd.token + "^done" + (r.s.empty() ? "" : "," + r.s));
}

static void error(const Command& cmd, const std::string& msg) {
  emit(cmd.token + "^error," + Results().str("msg", msg).s);
}

//------------------------------------------------------------------------------ The engine

static ComPtr<IDebugClient5> g_client;
static ComPtr<IDebugControl5> g_control;
static ComPtr<IDebugSymbols5> g_symbols;
static ComPtr<IDebugSystemObjects4> g_system;
static ComPtr<IDebugRegisters2> g_registers;
static ComPtr<IDebugDataSpaces4> g_data;
static ComPtr<IDataModelManager> g_manager;
static ComPtr<IDebugHost> g_host;
static ComPtr<IDebugHostEvaluator2> g_evaluator;

enum class State { Idle, Stopped, Running, Exited };
static State g_state = State::Idle;
static bool g_quit = false;

// What a breakpoint of ours is for
enum class BpKind { User, Temporary, Finish };
struct Breakpoint {
  BpKind kind = BpKind::User;
  std::wstring condition;
  long long ignore = 0;   // hits to let pass (those where the condition holds)
  ULONG64 stack = 0;      // Finish: the frame's stack pointer, which the return is above
  bool skip_out = false;  // Finish: stepping into, out of code skipped
};
static std::map<ULONG, Breakpoint> g_breakpoints;

// what happened during the last wait, recorded by the event callbacks
struct Event {
  enum Kind { None, Breakpoint, Exception } kind = None;
  ULONG bp_id = 0;
  EXCEPTION_RECORD64 exception = {};
  bool first_chance = false;
};
static Event g_event;
static bool g_exited = false;
static ULONG g_exit_code = 0;
static bool g_launching = false;

// a step under way: its kind, and the step-ins out of skipped code made for it
enum class Step { None, Over, Into };
static Step g_step = Step::None;
static int g_skips = 0;
static std::vector<std::wstring> g_skip_globs;

// the exception the program stopped for (its code), 0 for none: continuing passes it on to the
// program's handlers (else it would fault again)
static DWORD g_stop_exception = 0;

// an internal break (a command while running): the status to go on with once the commands are done
static ULONG g_resume_status = 0;

// the program's stdin (a pipe's end), nil with a console of its own
static HANDLE g_child_stdin = nullptr;

// variables' objects by reference, until the program runs again
static std::vector<ComPtr<IModelObject>> g_refs;

static std::wstring g_engine_dir, g_symbol_path, g_command_line;
static bool g_new_console = false;

static bool in_engine_thread = true;

//------------------------------------------------------------------------------ Callbacks

class Events : public DebugBaseEventCallbacksWide {
public:
  STDMETHOD_(ULONG, AddRef)() override { return 1; }
  STDMETHOD_(ULONG, Release)() override { return 1; }
  STDMETHOD(GetInterestMask)(PULONG mask) override {
    *mask = DEBUG_EVENT_BREAKPOINT | DEBUG_EVENT_EXCEPTION | DEBUG_EVENT_EXIT_PROCESS;
    return S_OK;
  }
  STDMETHOD(Breakpoint)(PDEBUG_BREAKPOINT2 bp) override;
  STDMETHOD(Exception)(PEXCEPTION_RECORD64 exception, ULONG first_chance) override {
    g_event.kind = Event::Exception;
    g_event.exception = *exception;
    g_event.first_chance = first_chance != 0;
    // the event filters (sx) decide: by default breakpoints and access violations stop
    // at once, C++ exceptions if unhandled
    return DEBUG_STATUS_NO_CHANGE;
  }
  STDMETHOD(ExitProcess)(ULONG code) override {
    g_exited = true;
    g_exit_code = code;
    return DEBUG_STATUS_BREAK;
  }
};
static Events g_events;

class OutputCallbacks : public IDebugOutputCallbacksWide {
public:
  STDMETHOD(QueryInterface)(REFIID iid, PVOID* out) override {
    if (IsEqualIID(iid, __uuidof(IUnknown)) || IsEqualIID(iid, __uuidof(IDebugOutputCallbacksWide))) {
      *out = this;
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHOD_(ULONG, AddRef)() override { return 1; }
  STDMETHOD_(ULONG, Release)() override { return 1; }
  STDMETHOD(Output)(ULONG mask, PCWSTR text) override {
    if (mask & (DEBUG_OUTPUT_NORMAL | DEBUG_OUTPUT_ERROR | DEBUG_OUTPUT_WARNING)) emit("~" + cstr(utf8(text)));
    return S_OK;
  }
};
static OutputCallbacks g_output;

//------------------------------------------------------------------------------ Paths

// a file's path as the file system has it (its case, no 8.3 names), and whether it exists
static std::wstring canonical(const std::wstring& path, bool* exists = nullptr) {
  static std::map<std::wstring, std::pair<std::wstring, bool>> cache;
  auto it = cache.find(path);
  if (it == cache.end()) {
    std::wstring result = path;
    bool found = false;
    HANDLE h = CreateFileW(path.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
    if (h != INVALID_HANDLE_VALUE) {
      wchar_t buf[MAX_PATH * 4];
      DWORD n = GetFinalPathNameByHandleW(h, buf, (DWORD)std::size(buf), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
      if (n > 0 && n < std::size(buf)) {
        result.assign(buf, n);
        if (result.rfind(L"\\\\?\\UNC\\", 0) == 0) result = L"\\" + result.substr(7);
        else if (result.rfind(L"\\\\?\\", 0) == 0) result = result.substr(4);
      }
      found = true;
      CloseHandle(h);
    }
    it = cache.emplace(path, std::make_pair(result, found)).first;
  }
  if (exists) *exists = it->second.second;
  return it->second.first;
}

// glob matching, without case: * matches within a directory, ** across
static bool glob(const wchar_t* p, const wchar_t* s) {
  for (; *p; p++, s++) {
    if (*p == L'*') {
      bool any = p[1] == L'*';
      while (*p == L'*') p++;
      for (;; s++) {
        if (glob(p, s)) return true;
        if (!*s || (!any && (*s == L'\\' || *s == L'/'))) return false;
      }
    }
    wchar_t a = *p == L'/' ? L'\\' : towlower(*p), b = *s == L'/' ? L'\\' : towlower(*s);
    if (!*s || (*p != L'?' && a != b)) return false;
  }
  return *s == 0;
}

//------------------------------------------------------------------------------ Threads and frames

static ULONG engine_thread(ULONG system_id) {
  ULONG id;
  if (FAILED(g_system->GetThreadIdBySystemId(system_id, &id))) return DEBUG_ANY_ID;
  return id;
}

// makes a thread (by system id; 0 for the current) and a frame of its the current scope
static bool select(long long thread, long long frame) {
  if (thread > 0) {
    ULONG id = engine_thread((ULONG)thread);
    if (id == DEBUG_ANY_ID || FAILED(g_system->SetCurrentThreadId(id))) return false;
  }
  if (frame >= 0 && FAILED(g_symbols->SetScopeFrameByIndexEx(DEBUG_FRAME_DEFAULT, (ULONG)frame))) return false;
  return true;
}

static ULONG current_thread() {
  ULONG id = 0;
  g_system->GetCurrentThreadSystemId(&id);
  return id;
}

struct Frame {
  DEBUG_STACK_FRAME_EX raw;
  ULONG64 lookup;  // the address its function and line are looked up by
  std::string func, module, file;
  ULONG line = 0;
  bool inlined = false;
};

static bool is_inline(const DEBUG_STACK_FRAME_EX& f) {
  INLINE_FRAME_CONTEXT c;
  c.ContextValue = f.InlineFrameContext;
  return f.InlineFrameContext != DBG_FRAME_IGNORE_INLINE && f.InlineFrameContext != DBG_FRAME_DEFAULT &&
         (c.FrameType & STACK_FRAME_TYPE_INLINE) != 0;
}

// the function and source line at an address
static void describe(Frame& f) {
  wchar_t name[1024];
  ULONG size;
  ULONG64 displacement;
  if (SUCCEEDED(g_symbols->GetNameByInlineContextWide(f.lookup, f.raw.InlineFrameContext, name, (ULONG)std::size(name), &size, &displacement))) {
    std::string full = utf8(name);
    size_t bang = full.find('!');
    if (bang != std::string::npos) {
      f.module = full.substr(0, bang);
      f.func = full.substr(bang + 1);
    } else {
      f.func = full;
    }
  } else {
    ULONG index;
    ULONG64 base;
    if (SUCCEEDED(g_symbols->GetModuleByOffset(f.raw.InstructionOffset, 0, &index, &base))) {
      wchar_t module[MAX_PATH];
      if (SUCCEEDED(g_symbols->GetModuleNameStringWide(DEBUG_MODNAME_MODULE, index, base, module, MAX_PATH, &size)))
        f.module = utf8(module);
    }
  }
  wchar_t file[MAX_PATH * 2];
  ULONG line;
  if (SUCCEEDED(g_symbols->GetLineByInlineContextWide(f.lookup, f.raw.InlineFrameContext, &line, file, (ULONG)std::size(file), &size, &displacement))) {
    f.file = utf8(canonical(file));
    f.line = line;
  }
}

// the current thread's frames, innermost first
static std::vector<Frame> frames(ULONG max) {
  std::vector<DEBUG_STACK_FRAME_EX> raw(max);
  ULONG n = 0;
  if (FAILED(g_control->GetStackTraceEx(0, 0, 0, raw.data(), max, &n))) return {};
  std::vector<Frame> result(n);
  for (ULONG i = 0; i < n; i++) {
    Frame& f = result[i];
    f.raw = raw[i];
    f.inlined = is_inline(raw[i]);
    // a caller's address is the call's return address, which may be the next line's: the
    // call's is before it (not for the function an inline frame is in: it's where it is)
    f.lookup = raw[i].InstructionOffset;
    if (i > 0 && !result[i - 1].inlined && f.lookup > 0) f.lookup--;
    describe(f);
  }
  return result;
}

static std::string frame_tuple(const Frame& f, size_t level) {
  Results r;
  r.num("level", (long long)level).str("addr", hex(f.raw.InstructionOffset)).str("func", f.func.empty() ? "??" : f.func);
  if (!f.file.empty()) r.str("file", f.file).str("fullname", f.file).num("line", f.line);
  else if (!f.module.empty()) r.str("from", f.module);
  return r.tuple();
}

//------------------------------------------------------------------------------ Values (the data model)

static bool init_model() {
  if (g_evaluator) return true;
  ComPtr<IHostDataModelAccess> access;
  if (FAILED(g_client.As(&access))) return false;
  if (FAILED(access->GetDataModel(&g_manager, &g_host))) return false;
  return SUCCEEDED(g_host.As(&g_evaluator));
}

static ModelObjectKind kind_of(IModelObject* obj) {
  ModelObjectKind kind = ObjectNoValue;
  obj->GetKind(&kind);
  return kind;
}

static ComPtr<IDebugHostType> type_of(IModelObject* obj) {
  ComPtr<IDebugHostType> type;
  obj->GetTypeInfo(&type);
  return type;
}

static std::string type_name(IModelObject* obj) {
  ComPtr<IDebugHostType> type = type_of(obj);
  BSTR name = nullptr;
  if (!type || FAILED(type->GetName(&name))) return {};
  return bstr(name);
}

// a type's kind, through typedefs
static TypeKind type_kind(IDebugHostType* type) {
  TypeKind kind = TypeIntrinsic;
  ComPtr<IDebugHostType> t = type;
  for (int i = 0; t && i < 16; i++) {
    if (FAILED(t->GetTypeKind(&kind))) return TypeIntrinsic;
    if (kind != TypeTypedef) break;
    ComPtr<IDebugHostType2> t2, base;
    if (FAILED(t.As(&t2)) || FAILED(t2->GetTypedefBaseType(&base))) break;
    t = base;
  }
  return kind;
}

static std::string variant_text(const VARIANT& v, TypeKind kind) {
  char buf[64];
  switch (v.vt) {
    case VT_BOOL: return v.boolVal ? "true" : "false";
    case VT_I1: {
      int c = v.cVal;
      if (c >= 32 && c < 127) snprintf(buf, sizeof buf, "%d '%c'", c, c);
      else snprintf(buf, sizeof buf, "%d", c);
      return buf;
    }
    case VT_UI1: snprintf(buf, sizeof buf, "%u", v.bVal); return buf;
    case VT_I2: snprintf(buf, sizeof buf, "%d", v.iVal); return buf;
    case VT_UI2: {
      unsigned c = v.uiVal;
      if (c >= 32 && c < 127) snprintf(buf, sizeof buf, "%u L'%c'", c, (char)c);
      else snprintf(buf, sizeof buf, "%u", c);
      return buf;
    }
    case VT_I4: case VT_INT: snprintf(buf, sizeof buf, "%d", v.lVal); return buf;
    case VT_UI4: case VT_UINT: snprintf(buf, sizeof buf, "%u", v.ulVal); return buf;
    case VT_I8:
      if (kind == TypePointer) return hex((ULONG64)v.llVal);
      snprintf(buf, sizeof buf, "%lld", v.llVal);
      return buf;
    case VT_UI8:
      if (kind == TypePointer) return hex(v.ullVal);
      snprintf(buf, sizeof buf, "%llu", v.ullVal);
      return buf;
    case VT_R4: snprintf(buf, sizeof buf, "%.9g", v.fltVal); return buf;
    case VT_R8: snprintf(buf, sizeof buf, "%.17g", v.dblVal); return buf;
    case VT_BSTR: return v.bstrVal ? utf8(v.bstrVal, (int)SysStringLen(v.bstrVal)) : std::string();
    case VT_EMPTY: return "";
  }
  return "?";
}

// the display string the data model has for an object (natvis's, the engine's for a native
// value), empty if none
static std::string display_string(IModelObject* obj) {
  ComPtr<IUnknown> unknown;
  ComPtr<IStringDisplayableConcept> concept;
  if (SUCCEEDED(obj->GetConcept(IID_IStringDisplayableConcept, &unknown, nullptr)) && SUCCEEDED(unknown.As(&concept))) {
    BSTR s = nullptr;
    if (SUCCEEDED(concept->ToDisplayString(obj, nullptr, &s))) return bstr(s);
  }
  return {};
}

static std::string error_text(IModelObject* obj, HRESULT hr) {
  if (obj) {
    std::string s = display_string(obj);
    if (!s.empty()) return s;
    VARIANT v;
    VariantInit(&v);
    if (SUCCEEDED(obj->GetIntrinsicValue(&v))) {
      s = variant_text(v, TypeIntrinsic);
      VariantClear(&v);
      if (!s.empty() && s != "?") return s;
    }
  }
  return hresult(hr);
}

struct Child {
  std::string name;
  ComPtr<IModelObject> obj;
};

static std::string value_text(IModelObject* obj, int depth = 0);

// an object's children, as dx lists them: a container's (natvis) elements and items, a
// struct's base classes and fields, an array's elements, what a pointer points to
static void children(IModelObject* obj, std::vector<Child>& out, size_t max, bool* more, const std::string& name = "") {
  if (more) *more = false;
  ModelObjectKind kind = kind_of(obj);
  if (kind == ObjectError || kind == ObjectNoValue || kind == ObjectMethod) return;
  ComPtr<IDebugHostType> type = type_of(obj);
  TypeKind tkind = type ? type_kind(type.Get()) : TypeIntrinsic;
  auto full = [&]() {
    if (out.size() < max) return false;
    if (more) *more = true;
    return true;
  };

  // a pointer: what it points to, its members if it has any
  if (type && tkind == TypePointer) {
    VARIANT v;
    VariantInit(&v);
    if (SUCCEEDED(obj->GetIntrinsicValueAs(VT_UI8, &v)) && v.ullVal == 0) return;
    ComPtr<IModelObject> target;
    if (FAILED(obj->Dereference(&target)) || !target || kind_of(target.Get()) == ObjectError) return;
    ComPtr<IDebugHostType> ttype = type_of(target.Get());
    TypeKind tk = ttype ? type_kind(ttype.Get()) : TypeIntrinsic;
    if (tk == TypeUDT) {
      children(target.Get(), out, max, more);
    } else if (tk != TypeFunction) {
      out.push_back({"*" + name, target});
    }
    return;
  }

  // keys: properties (a natvis container's [size]...), and with natvis, its items
  ComPtr<IKeyEnumerator> keys;
  bool has_keys = false;
  if (SUCCEEDED(obj->EnumerateKeyValues(&keys)) && keys) {
    BSTR key = nullptr;
    ComPtr<IModelObject> value;
    while (keys->GetNext(&key, &value, nullptr) == S_OK) {
      std::string k = bstr(key);
      key = nullptr;
      ModelObjectKind vk = value ? kind_of(value.Get()) : ObjectNoValue;
      if (value && vk != ObjectMethod && vk != ObjectPropertyAccessor) {
        if (full()) return;
        out.push_back({k, value});
        has_keys = true;
      }
      value.Reset();
    }
  }

  // iterable: elements, named by their indexes
  ComPtr<IUnknown> unknown;
  ComPtr<IIterableConcept> iterable;
  bool is_iterable = false;
  if (SUCCEEDED(obj->GetConcept(IID_IIterableConcept, &unknown, nullptr)) && SUCCEEDED(unknown.As(&iterable))) {
    ULONG64 dims = 0;
    iterable->GetDefaultIndexDimensionality(obj, &dims);
    ComPtr<IModelIterator> it;
    if (SUCCEEDED(iterable->GetIterator(obj, &it)) && it) {
      is_iterable = true;
      std::vector<IModelObject*> indexers(dims ? dims : 1, nullptr);
      for (size_t i = 0;; i++) {
        ComPtr<IModelObject> element;
        HRESULT hr = it->GetNext(&element, dims, dims ? indexers.data() : nullptr, nullptr);
        if (hr != S_OK) break;
        std::string index;
        for (ULONG64 d = 0; d < dims; d++) {
          if (d) index += ",";
          index += indexers[d] ? value_text(indexers[d], 1) : "?";
          if (indexers[d]) indexers[d]->Release();
          indexers[d] = nullptr;
        }
        if (dims == 0) index = std::to_string(i);
        if (full()) return;
        out.push_back({"[" + index + "]", element});
      }
    }
  }

  // a struct (with no natvis view): base classes and fields
  if (!has_keys && !is_iterable && (kind == ObjectTargetObject || kind == ObjectTargetObjectReference)) {
    for (SymbolKind sk : {SymbolBaseClass, SymbolField}) {
      ComPtr<IRawEnumerator> raw;
      if (FAILED(obj->EnumerateRawValues(sk, 0, &raw)) || !raw) continue;
      BSTR key = nullptr;
      SymbolKind found;
      ComPtr<IModelObject> value;
      while (raw->GetNext(&key, &found, &value) == S_OK) {
        std::string k = bstr(key);
        key = nullptr;
        if (value) {
          if (full()) return;
          if (sk == SymbolBaseClass) {
            std::string t = type_name(value.Get());
            if (!t.empty()) k = t;
          }
          out.push_back({k, value});
        }
        value.Reset();
      }
    }
  }
}

static bool has_children(IModelObject* obj) {
  std::vector<Child> c;
  children(obj, c, 1, nullptr);
  return !c.empty();
}

// a character pointer's string, quoted, if it points to one (char, wchar_t...)
static std::string pointed_string(IDebugHostType* type, ULONG64 address) {
  ComPtr<IDebugHostType> target;
  if (!type || FAILED(type->GetBaseType(&target)) || !target || address == 0) return {};
  BSTR b = nullptr;
  if (FAILED(target->GetName(&b))) return {};
  std::string name = bstr(b);
  for (const char* prefix : {"const ", "volatile "})
    if (name.rfind(prefix, 0) == 0) name = name.substr(strlen(prefix));
  const size_t max = 512;
  if (name == "char" || name == "signed char" || name == "unsigned char" || name == "char8_t") {
    std::string s(max, '\0');
    ULONG n = 0;
    if (FAILED(g_data->ReadMultiByteStringVirtual(address, max, s.data(), max, &n))) return {};
    s.resize(strnlen(s.c_str(), max));
    return cstr(s);
  }
  if (name == "wchar_t" || name == "char16_t" || name == "unsigned short") {
    std::wstring w(max, L'\0');
    ULONG n = 0;
    if (FAILED(g_data->ReadUnicodeStringVirtualWide(address, max * 2, w.data(), max, &n))) return {};
    w.resize(wcsnlen(w.c_str(), max));
    return "L" + cstr(utf8(w));
  }
  return {};
}

// an object's value as text: its display string, else for a struct its members',
// {a = 1, b = {...}}
static std::string value_text(IModelObject* obj, int depth) {
  ModelObjectKind kind = kind_of(obj);
  if (kind == ObjectError) return "<" + error_text(obj, E_FAIL) + ">";
  std::string s = display_string(obj);
  ComPtr<IDebugHostType> type = type_of(obj);
  TypeKind tkind = type ? type_kind(type.Get()) : TypeIntrinsic;
  if (s.empty() && (kind == ObjectIntrinsic || tkind == TypePointer || tkind == TypeEnum)) {
    VARIANT v;
    VariantInit(&v);
    if (SUCCEEDED(obj->GetIntrinsicValue(&v))) {
      s = variant_text(v, tkind);
      if (tkind == TypePointer && (v.vt == VT_UI8 || v.vt == VT_I8)) {
        std::string str = pointed_string(type.Get(), v.ullVal);
        if (!str.empty()) s += " " + str;
      }
      VariantClear(&v);
    }
  }
  if (!s.empty()) return s;
  if (depth > 0) return "{...}";
  std::vector<Child> members;
  bool more = false;
  children(obj, members, SUMMARY_MEMBERS, &more);
  if (members.empty()) return kind == ObjectNoValue ? "" : "{}";
  std::string summary = "{";
  for (size_t i = 0; i < members.size(); i++) {
    if (i) summary += ", ";
    summary += members[i].name + " = " + value_text(members[i].obj.Get(), depth + 1);
  }
  return summary + (more ? ", ...}" : "}");
}

static int add_ref(const ComPtr<IModelObject>& obj) {
  g_refs.push_back(obj);
  return (int)g_refs.size();
}

// a variable: name, value, type, and ref if it has children
static std::string variable_tuple(const std::string& name, IModelObject* obj) {
  Results r;
  r.str("name", name).str("value", value_text(obj));
  std::string type = type_name(obj);
  if (!type.empty()) r.str("type", type);
  if (has_children(obj)) r.num("ref", add_ref(obj));
  return r.tuple();
}

// evaluates an expression (C++, with dx's extensions) in the current scope
static HRESULT evaluate(const std::string& expression, ComPtr<IModelObject>& result, std::string& err) {
  if (!init_model()) {
    err = "no data model in this dbgeng.dll";
    return E_NOTIMPL;
  }
  ComPtr<IDebugHostContext> context;
  HRESULT hr = g_host->GetCurrentContext(&context);
  if (FAILED(hr)) {
    err = "no context: " + hresult(hr);
    return hr;
  }
  result.Reset();
  hr = g_evaluator->EvaluateExtendedExpression(context.Get(), wide(expression).c_str(), nullptr, &result, nullptr);
  if (FAILED(hr) || (result && kind_of(result.Get()) == ObjectError)) {
    err = error_text(result.Get(), hr);
    result.Reset();
    return FAILED(hr) ? hr : E_FAIL;
  }
  return S_OK;
}

static bool truthy(IModelObject* obj) {
  VARIANT v;
  VariantInit(&v);
  if (SUCCEEDED(obj->GetIntrinsicValueAs(VT_BOOL, &v))) return v.boolVal != 0;
  if (SUCCEEDED(obj->GetIntrinsicValueAs(VT_UI8, &v))) return v.ullVal != 0;
  return true;
}

//------------------------------------------------------------------------------ Breakpoints

STDMETHODIMP Events::Breakpoint(PDEBUG_BREAKPOINT2 bp) {
  ULONG id = 0;
  bp->GetId(&id);
  auto it = g_breakpoints.find(id);
  if (it != g_breakpoints.end()) {
    ::Breakpoint& b = it->second;
    if (b.kind == BpKind::Finish) {
      // a recursive call's return, deeper than the frame's
      ULONG64 sp = 0;
      g_registers->GetStackOffset(&sp);
      if (sp <= b.stack) return DEBUG_STATUS_GO;
    }
    if (!b.condition.empty()) {
      ComPtr<IModelObject> result;
      std::string err;
      if (SUCCEEDED(evaluate(utf8(b.condition), result, err))) {
        if (!truthy(result.Get())) return DEBUG_STATUS_GO;
      } else {
        log("Breakpoint " + std::to_string(id) + "'s condition: " + err);
      }
    }
    if (b.ignore > 0) {
      b.ignore--;
      return DEBUG_STATUS_GO;
    }
  }
  g_event.kind = Event::Breakpoint;
  g_event.bp_id = id;
  return DEBUG_STATUS_BREAK;
}

// (breakpoints are the engine's: not reference counted, gone once removed)
static void remove_breakpoint(ULONG id) {
  PDEBUG_BREAKPOINT2 bp = nullptr;
  if (SUCCEEDED(g_control->GetBreakpointById2(id, &bp))) g_control->RemoveBreakpoint2(bp);
  g_breakpoints.erase(id);
}

static void remove_temporary_breakpoints() {
  std::vector<ULONG> ids;
  for (auto& [id, b] : g_breakpoints) if (b.kind != BpKind::User) ids.push_back(id);
  for (ULONG id : ids) remove_breakpoint(id);
}

// a breakpoint's location: file and line (actual), if it has one
static std::string location_results(IDebugBreakpoint2* bp, Results& r) {
  ULONG flags = 0;
  bp->GetFlags(&flags);
  ULONG64 offset = 0;
  if ((flags & DEBUG_BREAKPOINT_DEFERRED) || FAILED(bp->GetOffset(&offset))) {
    r.str("pending", "1");
    return {};
  }
  r.str("addr", hex(offset));
  wchar_t file[MAX_PATH * 2];
  ULONG line, size;
  ULONG64 displacement;
  if (SUCCEEDED(g_symbols->GetLineByOffsetWide(offset, &line, file, (ULONG)std::size(file), &size, &displacement))) {
    std::string f = utf8(canonical(file));
    r.str("file", f).str("fullname", f).num("line", line);
    return f;
  }
  return {};
}

// a location as dbgeng's expression: file:line as a source line expression
static std::wstring location_expression(const std::string& location) {
  size_t colon = location.rfind(':');
  if (colon != std::string::npos && colon > 1 && colon + 1 < location.size() &&
      std::all_of(location.begin() + colon + 1, location.end(), [](char c) { return isdigit((unsigned char)c); })) {
    return L"`" + wide(location) + L"`";
  }
  return wide(location);
}

// adds a code breakpoint at an expression
static HRESULT add_breakpoint(const std::wstring& expression, BpKind kind, PDEBUG_BREAKPOINT2& bp, std::string& err) {
  HRESULT hr = g_control->AddBreakpoint2(DEBUG_BREAKPOINT_CODE, DEBUG_ANY_ID, &bp);
  if (FAILED(hr)) {
    err = "can't add a breakpoint: " + hresult(hr);
    return hr;
  }
  hr = bp->SetOffsetExpressionWide(expression.c_str());
  if (FAILED(hr)) {
    g_control->RemoveBreakpoint2(bp);
    bp = nullptr;
    err = "No code at " + utf8(expression);
    return hr;
  }
  bp->AddFlags(DEBUG_BREAKPOINT_ENABLED);
  ULONG id;
  bp->GetId(&id);
  g_breakpoints[id].kind = kind;
  return S_OK;
}

// -break-insert [-t] [-f] [-c CONDITION] [-i IGNORE] LOCATION
static void cmd_break_insert(Command& cmd) {
  bool temporary = cmd.flag("-t");
  cmd.flag("-f");
  std::string condition;
  long long ignore = 0;
  cmd.option("-c", condition);
  cmd.option("-i", ignore);
  if (cmd.args.empty()) return error(cmd, "no location");
  PDEBUG_BREAKPOINT2 bp = nullptr;
  std::string err;
  if (FAILED(add_breakpoint(location_expression(cmd.args[0]), temporary ? BpKind::Temporary : BpKind::User, bp, err)))
    return error(cmd, err);
  ULONG id;
  bp->GetId(&id);
  g_breakpoints[id].condition = wide(condition);
  g_breakpoints[id].ignore = ignore;
  Results b;
  b.num("number", id).str("disp", temporary ? "del" : "keep");
  location_results(bp, b);
  done(cmd, Results().raw("bkpt", b.tuple()));
}

static void cmd_break_delete(Command& cmd) {
  for (auto& a : cmd.args) remove_breakpoint((ULONG)strtoul(a.c_str(), nullptr, 10));
  done(cmd);
}

//------------------------------------------------------------------------------ Running

static void running(const Command* cmd) {
  g_refs.clear();
  g_event = Event();
  g_state = State::Running;
  if (cmd) emit(cmd->token + "^running");
  emit("*running,thread-id=\"all\"");
}

static bool resume(Command& cmd, ULONG status) {
  if (g_state != State::Stopped) {
    error(cmd, g_state == State::Running ? "The program is running" : "The program is not being run");
    return false;
  }
  HRESULT hr = g_control->SetExecutionStatus(status);
  if (FAILED(hr)) {
    error(cmd, "can't resume: " + hresult(hr));
    return false;
  }
  running(&cmd);
  return true;
}

// sets a breakpoint where the current thread's frame at a level returns to
static bool finish_breakpoint(size_t level, bool skip_out, std::string& err) {
  std::vector<Frame> fs = frames((ULONG)level + 2);
  if (level + 1 >= fs.size()) {
    err = "\"finish\" not meaningful in the outermost frame";
    return false;
  }
  const Frame& f = fs[level];
  if (f.inlined) {
    err = "can't step out of an inlined function";
    return false;
  }
  PDEBUG_BREAKPOINT2 bp = nullptr;
  HRESULT hr = g_control->AddBreakpoint2(DEBUG_BREAKPOINT_CODE, DEBUG_ANY_ID, &bp);
  if (FAILED(hr)) {
    err = hresult(hr);
    return false;
  }
  bp->SetOffset(f.raw.ReturnOffset);
  ULONG thread;
  g_system->GetCurrentThreadId(&thread);
  bp->SetMatchThreadId(thread);
  bp->AddFlags(DEBUG_BREAKPOINT_ENABLED);
  ULONG id;
  bp->GetId(&id);
  ::Breakpoint& b = g_breakpoints[id];
  b.kind = BpKind::Finish;
  b.stack = f.raw.StackOffset;
  b.skip_out = skip_out;
  return true;
}

static void cmd_exec_continue(Command& cmd) {
  g_step = Step::None;
  bool pass = g_stop_exception != 0 && g_stop_exception != EXCEPTION_BREAKPOINT;
  resume(cmd, pass ? DEBUG_STATUS_GO_NOT_HANDLED : DEBUG_STATUS_GO);
}

static void cmd_exec_step(Command& cmd, Step step) {
  long long thread = 0;
  cmd.option("--thread", thread);
  if (g_state == State::Stopped && !select(thread, -1)) return error(cmd, "no thread " + std::to_string(thread));
  g_skips = 0;
  if (resume(cmd, step == Step::Over ? DEBUG_STATUS_STEP_OVER : DEBUG_STATUS_STEP_INTO)) g_step = step;
}

static void cmd_exec_finish(Command& cmd) {
  long long thread = 0, frame = 0;
  cmd.option("--thread", thread);
  cmd.option("--frame", frame);
  if (g_state != State::Stopped) return error(cmd, "The program is not stopped");
  if (!select(thread, -1)) return error(cmd, "no thread " + std::to_string(thread));
  std::string err;
  if (!finish_breakpoint((size_t)frame, false, err)) return error(cmd, err);
  g_step = Step::None;
  resume(cmd, DEBUG_STATUS_GO);
}

// -exec-run [--start]: lets the program go from its initial break; --start stops at main
static void cmd_exec_run(Command& cmd) {
  if (cmd.flag("--start")) {
    // the program's module: the first
    std::wstring module;
    ULONG64 base;
    wchar_t name[MAX_PATH];
    ULONG size;
    if (SUCCEEDED(g_symbols->GetModuleByIndex(0, &base)) &&
        SUCCEEDED(g_symbols->GetModuleNameStringWide(DEBUG_MODNAME_MODULE, 0, base, name, MAX_PATH, &size)))
      module = std::wstring(name) + L"!";
    bool found = false;
    for (const wchar_t* entry : {L"main", L"wmain", L"WinMain", L"wWinMain"}) {
      ULONG64 offset;
      if (FAILED(g_symbols->GetOffsetByNameWide((module + entry).c_str(), &offset))) continue;
      PDEBUG_BREAKPOINT2 bp = nullptr;
      std::string err;
      if (SUCCEEDED(add_breakpoint(module + entry, BpKind::Temporary, bp, err))) {
        found = true;
        break;
      }
    }
    if (!found) log("No main function: running");
  }
  g_step = Step::None;
  resume(cmd, DEBUG_STATUS_GO);
}

//------------------------------------------------------------------------------ Stops

static std::string exception_name(DWORD code) {
  switch (code) {
    case EXCEPTION_ACCESS_VIOLATION: return "Access violation";
    case EXCEPTION_ARRAY_BOUNDS_EXCEEDED: return "Array bounds exceeded";
    case EXCEPTION_BREAKPOINT: return "Breakpoint";
    case EXCEPTION_DATATYPE_MISALIGNMENT: return "Datatype misalignment";
    case EXCEPTION_FLT_DIVIDE_BY_ZERO: return "Floating-point division by zero";
    case EXCEPTION_FLT_INVALID_OPERATION: return "Floating-point invalid operation";
    case EXCEPTION_ILLEGAL_INSTRUCTION: return "Illegal instruction";
    case EXCEPTION_IN_PAGE_ERROR: return "In-page error";
    case EXCEPTION_INT_DIVIDE_BY_ZERO: return "Integer division by zero";
    case EXCEPTION_INT_OVERFLOW: return "Integer overflow";
    case EXCEPTION_PRIV_INSTRUCTION: return "Privileged instruction";
    case EXCEPTION_STACK_OVERFLOW: return "Stack overflow";
    case 0xC0000409: return "Stack buffer overrun";
    case 0xC0000374: return "Heap corruption";
    case 0xC000013A: return "Ctrl+C";
    case 0x40010005: return "Ctrl+C";
    case 0xE06D7363: return "C++ exception";
    case 0x80000004: return "Single step";
  }
  char buf[32];
  snprintf(buf, sizeof buf, "Exception 0x%08lx", (unsigned long)code);
  return buf;
}

static std::string exception_description(const EXCEPTION_RECORD64& e, bool first_chance) {
  std::string s = exception_name(e.ExceptionCode);
  if (e.ExceptionCode == EXCEPTION_ACCESS_VIOLATION && e.NumberParameters >= 2) {
    const char* what = e.ExceptionInformation[0] == 0 ? "reading" : e.ExceptionInformation[0] == 8 ? "executing" : "writing";
    s += std::string(" ") + what + " " + hex(e.ExceptionInformation[1]);
  }
  if (!first_chance) s += " (unhandled)";
  return s;
}

// whether a breakpoint exception is a break-in's (an interrupt's): in ntdll!DbgBreakPoint
static bool is_break_in(const Event& e) {
  if (e.kind != Event::Exception || e.exception.ExceptionCode != EXCEPTION_BREAKPOINT) return false;
  wchar_t name[256];
  ULONG size;
  ULONG64 displacement;
  if (FAILED(g_symbols->GetNameByOffsetWide(e.exception.ExceptionAddress, name, 256, &size, &displacement))) return false;
  return _wcsicmp(name, L"ntdll!DbgBreakPoint") == 0;
}

static std::atomic<bool> g_pause_requested{false}, g_internal_requested{false};

// whether a step into ended in code to skip: its source isn't there, or matches a glob
static bool in_skipped_code() {
  std::vector<Frame> fs = frames(1);
  if (fs.empty()) return false;
  if (fs[0].file.empty()) return true;
  bool exists = false;
  std::wstring file = canonical(wide(fs[0].file), &exists);
  if (!exists) return true;
  for (auto& g : g_skip_globs) if (glob(g.c_str(), file.c_str())) return true;
  return false;
}

static void wait_for_event();

// what the program stopped for, as a *stopped record, or false to go on silently (with
// g_resume_status)
static DWORD g_event_exception = 0;

static bool stop_record(bool pause, std::string& record) {
  Event e = g_event;
  g_event = Event();
  g_event_exception = e.kind == Event::Exception ? e.exception.ExceptionCode : 0;
  Results r;
  if (is_break_in(e)) {
    if (!pause) {
      // an internal break, or an interrupt come late: carry on
      g_resume_status = DEBUG_STATUS_GO;
      return false;
    }
    r.str("reason", "interrupted").str("description", "Paused");
    // the break-in's thread is the engine's: the program's first instead
    ULONG ids[1], system_ids[1];
    if (SUCCEEDED(g_system->GetThreadIdsByIndex(0, 1, ids, system_ids))) g_system->SetCurrentThreadId(ids[0]);
  } else if (e.kind == Event::Breakpoint) {
    auto it = g_breakpoints.find(e.bp_id);
    BpKind kind = it == g_breakpoints.end() ? BpKind::User : it->second.kind;
    if (kind == BpKind::Finish) {
      if (it->second.skip_out) {
        // out of skipped code: on stepping into
        remove_breakpoint(e.bp_id);
        g_resume_status = DEBUG_STATUS_STEP_INTO;
        g_step = Step::Into;
        return false;
      }
      r.str("reason", "function-finished");
    } else {
      r.str("reason", "breakpoint-hit").num("bkptno", e.bp_id).str("disp", kind == BpKind::Temporary ? "del" : "keep");
    }
  } else if (e.kind == Event::Exception) {
    std::string name = exception_name(e.exception.ExceptionCode);
    r.str("reason", "exception-received").str("signal-name", name)
     .str("description", exception_description(e.exception, e.first_chance));
    if (e.exception.ExceptionCode == EXCEPTION_BREAKPOINT) r.str("description", "Breakpoint (__debugbreak)");
  } else if (g_step != Step::None) {
    if (g_step == Step::Into && in_skipped_code() && g_skips < MAX_SKIPS) {
      std::string err;
      if (finish_breakpoint(0, true, err)) {
        g_skips++;
        g_resume_status = DEBUG_STATUS_GO;
        return false;
      }
    }
    r.str("reason", "end-stepping-range");
  } else {
    r.str("reason", "interrupted").str("description", "Paused");
  }
  ULONG thread = current_thread();
  r.num("thread-id", thread);
  std::vector<Frame> fs = frames(1);
  if (!fs.empty()) r.raw("frame", frame_tuple(fs[0], 0));
  record = "*stopped," + r.s;
  return true;
}

static void wait_for_event();

//------------------------------------------------------------------------------ The command queue

static std::mutex g_queue_lock;
static std::condition_variable g_queue_cv;
static std::deque<Command> g_queue;
// whether the engine waits for the program (WaitForEvent), under g_queue_lock
static bool g_waiting = false;

static void wait_for_event() {
  HRESULT hr = g_control->WaitForEvent(0, INFINITE);
  {
    std::lock_guard<std::mutex> lock(g_queue_lock);
    g_waiting = false;
  }
  bool pause = g_pause_requested.exchange(false);
  g_internal_requested = false;
  if (g_exited) {
    g_state = State::Exited;
    Results r;
    r.str("reason", "exited").num("exit-code", g_exit_code);
    if (g_exit_code >= 0xC0000000) {
      char buf[64];
      snprintf(buf, sizeof buf, "Exited with 0x%08lX", (unsigned long)g_exit_code);
      r.str("description", buf);
    }
    emit("*stopped," + r.s);
    return;
  }
  if (FAILED(hr)) {
    // no program any more
    g_state = State::Exited;
    log("WaitForEvent: " + hresult(hr));
    emit("*stopped," + Results().str("reason", "exited").num("exit-code", g_exit_code).s);
    return;
  }
  if (g_launching) return;
  std::string record;
  if (!stop_record(pause, record)) return;
  remove_temporary_breakpoints();
  g_step = Step::None;
  g_state = State::Stopped;
  g_stop_exception = g_event_exception;
  emit(record);
}

//------------------------------------------------------------------------------ Queries

static void cmd_stack_list_frames(Command& cmd) {
  long long thread = 0;
  cmd.option("--thread", thread);
  if (!select(thread, -1)) return error(cmd, "no thread " + std::to_string(thread));
  size_t low = 0, high = 1000;
  if (cmd.args.size() >= 2) {
    low = strtoul(cmd.args[0].c_str(), nullptr, 10);
    high = strtoul(cmd.args[1].c_str(), nullptr, 10);
  }
  std::vector<Frame> fs = frames((ULONG)high + 1);
  std::vector<std::string> items;
  for (size_t i = low; i < fs.size() && i <= high; i++) items.push_back("frame=" + frame_tuple(fs[i], i));
  done(cmd, Results().raw("stack", list(items)));
}

// a scope's variables, @$curframe.Parameters or .LocalVariables, as name and object
static bool scope_variables(bool arguments, std::vector<Child>& out, std::string& err) {
  ComPtr<IModelObject> scope;
  if (FAILED(evaluate(arguments ? "@$curframe.Parameters" : "@$curframe.LocalVariables", scope, err))) return false;
  ComPtr<IKeyEnumerator> keys;
  if (FAILED(scope->EnumerateKeyValues(&keys)) || !keys) return true;
  BSTR key = nullptr;
  ComPtr<IModelObject> value;
  while (keys->GetNext(&key, &value, nullptr) == S_OK) {
    std::string k = bstr(key);
    key = nullptr;
    if (value && kind_of(value.Get()) != ObjectMethod) out.push_back({k, value});
    value.Reset();
  }
  return true;
}

// -stack-list-arguments [--thread T] [--simple-values] LOW HIGH
static void cmd_stack_list_arguments(Command& cmd) {
  long long thread = 0;
  cmd.option("--thread", thread);
  cmd.flag("--simple-values");
  cmd.flag("--no-values");
  cmd.flag("--all-values");
  if (!select(thread, -1)) return error(cmd, "no thread " + std::to_string(thread));
  size_t low = 0, high = 100;
  if (cmd.args.size() >= 2) {
    low = strtoul(cmd.args[0].c_str(), nullptr, 10);
    high = strtoul(cmd.args[1].c_str(), nullptr, 10);
  }
  std::vector<Frame> fs = frames((ULONG)high + 1);
  std::vector<std::string> items;
  for (size_t i = low; i < fs.size() && i <= high; i++) {
    // only frames with source have arguments worth the time
    if (fs[i].file.empty() || FAILED(g_symbols->SetScopeFrameByIndexEx(DEBUG_FRAME_DEFAULT, (ULONG)i))) continue;
    std::vector<Child> vars;
    std::string err;
    scope_variables(true, vars, err);
    std::vector<std::string> args;
    for (auto& v : vars) args.push_back(Results().str("name", v.name).str("value", value_text(v.obj.Get(), 1)).tuple());
    items.push_back("frame=" + Results().num("level", (long long)i).raw("args", list(args)).tuple());
  }
  done(cmd, Results().raw("stack-args", list(items)));
}

static std::string thread_name(ULONG engine_id) {
  using GetThreadDescriptionFn = HRESULT(WINAPI*)(HANDLE, PWSTR*);
  static auto get = (GetThreadDescriptionFn)GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "GetThreadDescription");
  ULONG64 handle = 0;
  if (!get || FAILED(g_system->SetCurrentThreadId(engine_id)) || FAILED(g_system->GetCurrentThreadHandle(&handle))) return {};
  PWSTR description = nullptr;
  std::string name;
  if (SUCCEEDED(get((HANDLE)handle, &description)) && description) {
    name = utf8(description);
    LocalFree(description);
  }
  return name;
}

static void cmd_thread_info(Command& cmd) {
  ULONG current = 0;
  g_system->GetCurrentThreadId(&current);
  ULONG n = 0;
  g_system->GetNumberThreads(&n);
  std::vector<ULONG> ids(n), system_ids(n);
  if (n > 0) g_system->GetThreadIdsByIndex(0, n, ids.data(), system_ids.data());
  std::vector<std::string> items;
  for (ULONG i = 0; i < n; i++) {
    Results t;
    t.num("id", system_ids[i]).str("target-id", "Thread " + std::to_string(system_ids[i]));
    std::string name = thread_name(ids[i]);
    if (!name.empty()) t.str("name", name);
    if (SUCCEEDED(g_system->SetCurrentThreadId(ids[i]))) {
      std::vector<Frame> fs = frames(1);
      if (!fs.empty()) t.raw("frame", frame_tuple(fs[0], 0));
    }
    items.push_back(t.tuple());
  }
  g_system->SetCurrentThreadId(current);
  done(cmd, Results().raw("threads", list(items)).num("current-thread-id", current_thread()));
}

// -lite-variables --thread T --frame L [--arguments]: a frame's locals (or arguments)
static void cmd_variables(Command& cmd) {
  long long thread = 0, frame = 0;
  cmd.option("--thread", thread);
  cmd.option("--frame", frame);
  bool arguments = cmd.flag("--arguments");
  if (!select(thread, frame)) return error(cmd, "no frame " + std::to_string(frame));
  std::vector<Child> vars;
  std::string err;
  if (!scope_variables(arguments, vars, err)) return error(cmd, err);
  std::vector<std::string> items;
  for (auto& v : vars) items.push_back(variable_tuple(v.name, v.obj.Get()));
  done(cmd, Results().raw("variables", list(items)));
}

// -lite-children REF [NAME]: a variable's children
static void cmd_children(Command& cmd) {
  size_t ref = cmd.args.empty() ? 0 : strtoul(cmd.args[0].c_str(), nullptr, 10);
  if (ref < 1 || ref > g_refs.size()) return error(cmd, "stale reference");
  ComPtr<IModelObject> obj = g_refs[ref - 1];
  std::vector<Child> cs;
  bool more = false;
  children(obj.Get(), cs, MAX_CHILDREN, &more, cmd.args.size() > 1 ? cmd.args[1] : "");
  std::vector<std::string> items;
  for (auto& c : cs) items.push_back(variable_tuple(c.name, c.obj.Get()));
  Results r;
  r.raw("children", list(items));
  if (more) r.str("has_more", "1");
  done(cmd, r);
}

// -lite-evaluate --thread T --frame L EXPRESSION: as a variable
static void cmd_evaluate(Command& cmd) {
  long long thread = 0, frame = -1;
  cmd.option("--thread", thread);
  cmd.option("--frame", frame);
  if (cmd.args.empty()) return error(cmd, "no expression");
  if (!select(thread, frame)) return error(cmd, "no frame " + std::to_string(frame));
  ComPtr<IModelObject> result;
  std::string err;
  if (FAILED(evaluate(cmd.args[0], result, err))) return error(cmd, err);
  done(cmd, Results().raw("variable", variable_tuple(cmd.args[0], result.Get())));
}

// -data-evaluate-expression [--thread T] [--frame L] EXPRESSION
static void cmd_data_evaluate(Command& cmd) {
  long long thread = 0, frame = -1;
  cmd.option("--thread", thread);
  cmd.option("--frame", frame);
  if (cmd.args.empty()) return error(cmd, "no expression");
  if (!select(thread, frame)) return error(cmd, "no frame " + std::to_string(frame));
  ComPtr<IModelObject> result;
  std::string err;
  if (FAILED(evaluate(cmd.args[0], result, err))) return error(cmd, err);
  done(cmd, Results().str("value", value_text(result.Get())));
}

// -lite-function-lines --thread T --frame L: the file, first and last line with code of the
// frame's function
static void cmd_function_lines(Command& cmd) {
  long long thread = 0, frame = 0;
  cmd.option("--thread", thread);
  cmd.option("--frame", frame);
  if (!select(thread, -1)) return error(cmd, "no thread");
  std::vector<Frame> fs = frames((ULONG)frame + 1);
  if ((size_t)frame >= fs.size()) return error(cmd, "no frame");
  const Frame& f = fs[(size_t)frame];
  if (f.file.empty()) return error(cmd, "no source");
  // through the engine's dbghelp: the function's extent, and its lines
  static HMODULE dbghelp = GetModuleHandleW(L"dbghelp.dll");
  using SymFromAddrFn = BOOL(WINAPI*)(HANDLE, DWORD64, PDWORD64, PSYMBOL_INFOW);
  using SymGetLineFn = BOOL(WINAPI*)(HANDLE, DWORD64, PDWORD, PIMAGEHLP_LINEW64);
  using SymGetLineNextFn = BOOL(WINAPI*)(HANDLE, PIMAGEHLP_LINEW64);
  static auto sym_from_addr = dbghelp ? (SymFromAddrFn)GetProcAddress(dbghelp, "SymFromAddrW") : nullptr;
  static auto sym_get_line = dbghelp ? (SymGetLineFn)GetProcAddress(dbghelp, "SymGetLineFromAddrW64") : nullptr;
  static auto sym_get_line_next = dbghelp ? (SymGetLineNextFn)GetProcAddress(dbghelp, "SymGetLineNextW64") : nullptr;
  ULONG64 process = 0;
  if (!sym_from_addr || !sym_get_line || !sym_get_line_next || FAILED(g_system->GetCurrentProcessHandle(&process)))
    return error(cmd, "no dbghelp");
  struct { SYMBOL_INFOW info; wchar_t name[512]; } symbol = {};
  symbol.info.SizeOfStruct = sizeof(SYMBOL_INFOW);
  symbol.info.MaxNameLen = 512;
  DWORD64 displacement;
  if (!sym_from_addr((HANDLE)process, f.lookup, &displacement, &symbol.info) || symbol.info.Size == 0)
    return error(cmd, "no function");
  ULONG64 start = symbol.info.Address, end = start + symbol.info.Size;
  IMAGEHLP_LINEW64 line = {sizeof line};
  DWORD line_displacement;
  if (!sym_get_line((HANDLE)process, start, &line_displacement, &line)) return error(cmd, "no lines");
  std::wstring file = line.FileName;
  ULONG first = 0, last = 0;
  for (int i = 0; i < 100000 && line.Address < end; i++) {
    if (line.Address >= start && line.FileName && _wcsicmp(line.FileName, file.c_str()) == 0) {
      if (!first || line.LineNumber < first) first = line.LineNumber;
      if (line.LineNumber > last) last = line.LineNumber;
    }
    if (!sym_get_line_next((HANDLE)process, &line)) break;
  }
  if (canonical(file) != wide(f.file)) return error(cmd, "in another file");
  if (!first) return error(cmd, "no lines");
  done(cmd, Results().str("file", f.file).num("first", first).num("last", last));
}

// -interpreter-exec console COMMAND: a debugger command, as typed in cdb
static void cmd_console(Command& cmd) {
  if (cmd.args.size() < 2) return error(cmd, "usage: -interpreter-exec console COMMAND");
  bool was_stopped = g_state == State::Stopped;
  HRESULT hr = g_control->ExecuteWide(DEBUG_OUTCTL_THIS_CLIENT, wide(cmd.args[1]).c_str(), DEBUG_EXECUTE_NOT_LOGGED);
  if (FAILED(hr)) return error(cmd, "\"" + cmd.args[1] + "\" failed: " + hresult(hr));
  ULONG status = DEBUG_STATUS_BREAK;
  g_control->GetExecutionStatus(&status);
  // it resumed the program (g, p, t...)
  if (was_stopped && status != DEBUG_STATUS_BREAK && status != DEBUG_STATUS_NO_DEBUGGEE) {
    g_step = Step::None;
    return running(&cmd);
  }
  done(cmd);
}

// -lite-dx EXPRESSION: what the data model makes of an expression (for the plugin's development)
static void cmd_dx(Command& cmd) {
  if (cmd.args.empty()) return error(cmd, "no expression");
  ComPtr<IModelObject> obj;
  std::string err;
  if (FAILED(evaluate(cmd.args[0], obj, err))) return error(cmd, err);
  Results r;
  ComPtr<IDebugHostType> type = type_of(obj.Get());
  r.num("kind", kind_of(obj.Get())).str("type", type_name(obj.Get()))
   .num("typekind", type ? type_kind(type.Get()) : -1).str("display", display_string(obj.Get()));
  VARIANT v;
  VariantInit(&v);
  if (SUCCEEDED(obj->GetIntrinsicValue(&v))) {
    r.num("vt", v.vt).str("intrinsic", variant_text(v, TypeIntrinsic));
    VariantClear(&v);
  }
  std::vector<std::string> keys;
  ComPtr<IKeyEnumerator> ke;
  if (SUCCEEDED(obj->EnumerateKeyValues(&ke)) && ke) {
    BSTR key = nullptr;
    ComPtr<IModelObject> value;
    while (ke->GetNext(&key, &value, nullptr) == S_OK) {
      keys.push_back(cstr(bstr(key) + ":" + std::to_string(value ? kind_of(value.Get()) : -1)));
      key = nullptr;
      value.Reset();
    }
  }
  r.raw("keys", list(keys));
  std::vector<std::string> raws;
  ComPtr<IRawEnumerator> re;
  // (only a native object's: the data model crashes on others')
  ModelObjectKind kind = kind_of(obj.Get());
  if ((kind == ObjectTargetObject || kind == ObjectTargetObjectReference) &&
      SUCCEEDED(obj->EnumerateRawValues(SymbolField, 0, &re)) && re) {
    BSTR key = nullptr;
    SymbolKind sk;
    ComPtr<IModelObject> value;
    while (re->GetNext(&key, &sk, &value) == S_OK) {
      raws.push_back(cstr(bstr(key)));
      key = nullptr;
      value.Reset();
    }
  }
  r.raw("fields", list(raws));
  ComPtr<IUnknown> unknown;
  r.num("iterable", SUCCEEDED(obj->GetConcept(IID_IIterableConcept, &unknown, nullptr)));
  r.str("value", value_text(obj.Get()));
  done(cmd, r);
}

static void cmd_exit(Command& cmd) {
  if (g_state != State::Idle) {
    g_client->TerminateProcesses();
    g_client->EndSession(DEBUG_END_ACTIVE_TERMINATE);
  }
  emit(cmd.token + "^exit");
  g_quit = true;
}

//------------------------------------------------------------------------------ Launching

static std::wstring quote_argument(const std::wstring& a) {
  if (!a.empty() && a.find_first_of(L" \t\n\v\"") == std::wstring::npos) return a;
  std::wstring q = L"\"";
  for (size_t i = 0;; i++) {
    size_t backslashes = 0;
    while (i < a.size() && a[i] == L'\\') i++, backslashes++;
    if (i == a.size()) {
      q.append(backslashes * 2, L'\\');
      break;
    }
    if (a[i] == L'"') q.append(backslashes * 2 + 1, L'\\');
    else q.append(backslashes, L'\\');
    q += a[i];
  }
  return q + L"\"";
}

static void read_child_output(HANDLE pipe) {
  char buf[4096];
  DWORD n;
  while (ReadFile(pipe, buf, sizeof buf, &n, nullptr) && n > 0) emit("@" + cstr(std::string(buf, n)));
  CloseHandle(pipe);
}

// -lite-launch: starts the program, stopped at its initial break (its static DLLs loaded)
static void cmd_launch(Command& cmd) {
  if (g_state != State::Idle) return error(cmd, "already launched");
  // the program's stdout and stderr, and stdin: pipes, through this program's standard handles,
  // which it inherits
  HANDLE out_read = nullptr, out_write = nullptr, in_read = nullptr, in_write = nullptr;
  if (!g_new_console) {
    SECURITY_ATTRIBUTES sa = {sizeof sa, nullptr, TRUE};
    if (!CreatePipe(&out_read, &out_write, &sa, 1 << 20) || !CreatePipe(&in_read, &in_write, &sa, 1 << 16))
      return error(cmd, "can't make pipes");
    SetHandleInformation(out_read, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(in_write, HANDLE_FLAG_INHERIT, 0);
    SetStdHandle(STD_OUTPUT_HANDLE, out_write);
    SetStdHandle(STD_ERROR_HANDLE, out_write);
    SetStdHandle(STD_INPUT_HANDLE, in_read);
  }
  DEBUG_CREATE_PROCESS_OPTIONS options = {};
  options.CreateFlags = DEBUG_ONLY_THIS_PROCESS | (g_new_console ? CREATE_NEW_CONSOLE : 0);
  std::wstring command_line = g_command_line;
  HRESULT hr = g_client->CreateProcess2Wide(0, command_line.data(), &options, sizeof options, nullptr, nullptr);
  if (!g_new_console) {
    CloseHandle(out_write);
    CloseHandle(in_read);
  }
  if (FAILED(hr)) {
    if (out_read) CloseHandle(out_read);
    if (in_write) CloseHandle(in_write);
    char buf[256] = "";
    FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS, nullptr, HRESULT_CODE(hr), 0, buf, sizeof buf, nullptr);
    std::string why = buf;
    while (!why.empty() && (why.back() == '\n' || why.back() == '\r' || why.back() == '.')) why.pop_back();
    return error(cmd, "can't start the program: " + (why.empty() ? hresult(hr) : why));
  }
  if (out_read) std::thread(read_child_output, out_read).detach();
  g_child_stdin = in_write;
  // to its initial break
  g_state = State::Running;
  g_launching = true;
  wait_for_event();
  g_launching = false;
  g_event = Event();
  if (g_state == State::Exited) return error(cmd, "the program exited at once");
  g_state = State::Stopped;
  ULONG pid = 0;
  g_system->GetCurrentProcessSystemId(&pid);
  done(cmd, Results().num("pid", pid));
}

//------------------------------------------------------------------------------ Main

static void execute(Command& cmd) {
  const std::string& n = cmd.name;
  // an internal break: the program runs on
  bool internal = g_state == State::Running && g_resume_status != 0;
  if (internal) {
    if (n == "-exec-interrupt") {
      g_resume_status = 0;
      g_state = State::Stopped;
      done(cmd);
      Results r;
      r.str("reason", "interrupted").str("description", "Paused");
      ULONG ids[1], system_ids[1];
      if (SUCCEEDED(g_system->GetThreadIdsByIndex(0, 1, ids, system_ids))) g_system->SetCurrentThreadId(ids[0]);
      r.num("thread-id", current_thread());
      emit("*stopped," + r.s);
      return;
    }
    g_state = State::Stopped;
  }
  if (n == "-lite-launch") cmd_launch(cmd);
  else if (n == "-exec-run") cmd_exec_run(cmd);
  else if (n == "-exec-continue") cmd_exec_continue(cmd);
  else if (n == "-exec-next") cmd_exec_step(cmd, Step::Over);
  else if (n == "-exec-step") cmd_exec_step(cmd, Step::Into);
  else if (n == "-exec-finish") cmd_exec_finish(cmd);
  // a pause has been asked for already, as it came (or there's nothing to pause)
  else if (n == "-exec-interrupt") done(cmd);
  else if (n == "-break-insert") cmd_break_insert(cmd);
  else if (n == "-break-delete") cmd_break_delete(cmd);
  else if (n == "-stack-list-frames") cmd_stack_list_frames(cmd);
  else if (n == "-stack-list-arguments") cmd_stack_list_arguments(cmd);
  else if (n == "-thread-info") cmd_thread_info(cmd);
  else if (n == "-lite-variables") cmd_variables(cmd);
  else if (n == "-lite-children") cmd_children(cmd);
  else if (n == "-lite-evaluate") cmd_evaluate(cmd);
  else if (n == "-data-evaluate-expression") cmd_data_evaluate(cmd);
  else if (n == "-lite-function-lines") cmd_function_lines(cmd);
  else if (n == "-lite-skip-file") {
    if (!cmd.args.empty()) g_skip_globs.push_back(wide(cmd.args[0]));
    done(cmd);
  }
  else if (n == "-interpreter-exec") cmd_console(cmd);
  else if (n == "-lite-dx") cmd_dx(cmd);
  else if (n == "-gdb-exit") cmd_exit(cmd);
  else error(cmd, "Undefined command: \"" + n + "\"");
  if (internal && g_state == State::Stopped) g_state = State::Running;
}

static void read_commands() {
  HANDLE in = GetStdHandle(STD_INPUT_HANDLE);
  std::string buffer;
  char buf[4096];
  DWORD n;
  for (;;) {
    if (!ReadFile(in, buf, sizeof buf, &n, nullptr) || n == 0) {
      buffer = "-gdb-exit\n";
    } else {
      buffer.append(buf, n);
    }
    size_t nl;
    while ((nl = buffer.find('\n')) != std::string::npos) {
      std::string line = buffer.substr(0, nl);
      buffer.erase(0, nl + 1);
      if (!line.empty() && line.back() == '\r') line.pop_back();
      if (line.empty()) continue;
      Command cmd = parse_command(line);
      // input for the program: no need for the engine
      if (cmd.name == "-lite-input") {
        DWORD written;
        std::string text = cmd.args.empty() ? "" : cmd.args[0];
        if (g_child_stdin && WriteFile(g_child_stdin, text.data(), (DWORD)text.size(), &written, nullptr)) done(cmd);
        else error(cmd, "the program has no input");
        continue;
      }
      bool interrupt = false;
      bool exiting = cmd.name == "-gdb-exit";
      {
        std::lock_guard<std::mutex> lock(g_queue_lock);
        g_queue.push_back(cmd);
        if (g_waiting) {
          if (cmd.name == "-exec-interrupt") {
            interrupt = !g_pause_requested.exchange(true);
          } else if (!g_pause_requested && !g_internal_requested.exchange(true)) {
            interrupt = true;
          }
        }
      }
      g_queue_cv.notify_one();
      if (interrupt) g_control->SetInterrupt(DEBUG_INTERRUPT_ACTIVE);
      if (exiting) return;
    }
  }
}

static void engine_loop() {
  for (;;) {
    Command cmd;
    {
      std::unique_lock<std::mutex> lock(g_queue_lock);
      while (g_queue.empty()) {
        if (g_state == State::Running) {
          if (g_resume_status) {
            ULONG status = g_resume_status;
            g_resume_status = 0;
            g_control->SetExecutionStatus(status);
          }
          g_waiting = true;
          lock.unlock();
          wait_for_event();
          lock.lock();
          continue;
        }
        g_queue_cv.wait(lock);
      }
      cmd = g_queue.front();
      g_queue.pop_front();
    }
    execute(cmd);
    if (g_quit) return;
  }
}

static int fail(const std::string& message) {
  emit("&" + cstr("dbgeng-mi: " + message + "\n"));
  emit("^error," + Results().str("msg", message).s);
  return 1;
}

// a crash: says so, with a minidump in %TEMP% (through the engine's dbghelp)
static LONG WINAPI on_crash(EXCEPTION_POINTERS* e) {
  std::string message = "dbgeng-mi crashed: " + exception_name(e->ExceptionRecord->ExceptionCode) + " at " +
                        hex((ULONG64)e->ExceptionRecord->ExceptionAddress);
  using MiniDumpWriteDumpFn = BOOL(WINAPI*)(HANDLE, DWORD, HANDLE, MINIDUMP_TYPE, PMINIDUMP_EXCEPTION_INFORMATION,
                                            PMINIDUMP_USER_STREAM_INFORMATION, PMINIDUMP_CALLBACK_INFORMATION);
  HMODULE dbghelp = GetModuleHandleW(L"dbghelp.dll");
  auto write_dump = dbghelp ? (MiniDumpWriteDumpFn)GetProcAddress(dbghelp, "MiniDumpWriteDump") : nullptr;
  wchar_t path[MAX_PATH];
  DWORD n = GetTempPathW(MAX_PATH, path);
  if (write_dump && n > 0 && n < MAX_PATH - 20) {
    wcscat(path, L"dbgeng-mi.dmp");
    HANDLE file = CreateFileW(path, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, 0, nullptr);
    if (file != INVALID_HANDLE_VALUE) {
      MINIDUMP_EXCEPTION_INFORMATION info = {GetCurrentThreadId(), e, FALSE};
      if (write_dump(GetCurrentProcess(), GetCurrentProcessId(), file, MiniDumpWithIndirectlyReferencedMemory, &info, nullptr, nullptr))
        message += "; dump: " + utf8(path);
      CloseHandle(file);
    }
  }
  log(message);
  return EXCEPTION_EXECUTE_HANDLER;
}

int wmain(int argc, wchar_t** argv) {
  g_out = GetStdHandle(STD_OUTPUT_HANDLE);
  SetUnhandledExceptionFilter(on_crash);
  int i = 1;
  for (; i < argc; i++) {
    std::wstring a = argv[i];
    if (a == L"--") { i++; break; }
    if (a == L"--engine" && i + 1 < argc) g_engine_dir = argv[++i];
    else if (a == L"--symbol-path" && i + 1 < argc) g_symbol_path = argv[++i];
    else if (a == L"--new-console") g_new_console = true;
    else return fail("unknown option " + utf8(a));
  }
  if (i >= argc) return fail("usage: dbgeng-mi [--engine DIR] [--symbol-path PATH] [--new-console] -- PROGRAM [ARGUMENTS...]");
  for (int j = i; j < argc; j++) {
    if (j > i) g_command_line += L" ";
    g_command_line += quote_argument(argv[j]);
  }

  // the engine: the given directory's, its own DLLs (dbghelp...) beside it
  HMODULE dll;
  if (!g_engine_dir.empty()) {
    std::wstring path = g_engine_dir + L"\\dbgeng.dll";
    dll = LoadLibraryExW(path.c_str(), nullptr, LOAD_WITH_ALTERED_SEARCH_PATH);
    if (!dll) return fail("can't load " + utf8(path));
  } else {
    dll = LoadLibraryExW(L"dbgeng.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return fail("can't load dbgeng.dll");
  }
  using DebugCreateFn = HRESULT(STDAPICALLTYPE*)(REFIID, PVOID*);
  auto create = (DebugCreateFn)GetProcAddress(dll, "DebugCreate");
  if (!create) return fail("no DebugCreate in dbgeng.dll");
  HRESULT hr = create(__uuidof(IDebugClient5), (void**)g_client.GetAddressOf());
  if (FAILED(hr)) return fail("DebugCreate: " + hresult(hr));
  if (FAILED(g_client.As(&g_control)) || FAILED(g_client.As(&g_symbols)) || FAILED(g_client.As(&g_system)) ||
      FAILED(g_client.As(&g_registers)) || FAILED(g_client.As(&g_data)))
    return fail("this dbgeng.dll is too old");
  g_client->SetEventCallbacksWide(&g_events);
  g_client->SetOutputCallbacksWide(&g_output);
  g_control->AddEngineOptions(DEBUG_ENGOPT_INITIAL_BREAK);
  g_control->RemoveEngineOptions(DEBUG_ENGOPT_FINAL_BREAK);
  // stepping steps lines
  g_control->SetCodeLevel(DEBUG_LEVEL_SOURCE);
  // numbers in decimal, as in the source (natvis display strings too)
  g_control->SetRadix(10);
  if (!g_symbol_path.empty()) g_symbols->SetSymbolPathWide(g_symbol_path.c_str());
  g_symbols->AddSymbolOptions(0x10);  // SYMOPT_LOAD_LINES

  std::thread(read_commands).detach();
  engine_loop();
  ExitProcess(0);
}
