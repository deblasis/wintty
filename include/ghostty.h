// Ghostty's internal embedder API, a.k.a. "libghostty-internal".
//
// The only consumer of this API is the macOS app, and while it is fairly
// comprehensive, it is tailored to the needs of the macOS app and not designed
// for external use, hence why most functions are undocumented and some are
// macOS-specific (e.g. ones dealing with the Metal graphics API).
// 
// External embedders should instead use `libghostty-vt` or other related
// packages, which are extensively documented and designed from the ground up
// to be used in other software. Header files for which can be found in
// `include/ghostty/`.
#ifndef GHOSTTY_H
#define GHOSTTY_H

#ifdef __cplusplus
extern "C" {
#endif

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _MSC_VER
#include <BaseTsd.h>
typedef SSIZE_T ssize_t;
#else
#include <sys/types.h>
#endif

//-------------------------------------------------------------------
// Macros

#define GHOSTTY_SUCCESS 0

// Symbol visibility for shared library builds. On Windows, functions
// are exported from the DLL when building and imported when consuming.
// On other platforms with GCC/Clang, functions are marked with default
// visibility so they remain accessible when the library is built with
// -fvisibility=hidden. For static library builds, define GHOSTTY_STATIC
// before including this header to make this a no-op.
#ifndef GHOSTTY_API
#if defined(GHOSTTY_STATIC)
  #define GHOSTTY_API
#elif defined(_WIN32) || defined(_WIN64)
  #ifdef GHOSTTY_BUILD_SHARED
    #define GHOSTTY_API __declspec(dllexport)
  #else
    #define GHOSTTY_API __declspec(dllimport)
  #endif
#elif defined(__GNUC__) && __GNUC__ >= 4
  #define GHOSTTY_API __attribute__((visibility("default")))
#else
  #define GHOSTTY_API
#endif
#endif

// Pointers in this header are non-null unless marked otherwise, so importers
// such as Swift can enforce it. GHOSTTY_NULLABLE marks a pointer that may be
// null. GHOSTTY_NULL_UNSPECIFIED marks a field of a struct that callers
// zero-initialize before libghostty fills it in. GHOSTTY_NONNULL is only needed
// for nested pointers, which the default doesn't cover.
#if defined(__clang__)
  #define GHOSTTY_NONNULL _Nonnull
  #define GHOSTTY_NULLABLE _Nullable
  #define GHOSTTY_NULL_UNSPECIFIED _Null_unspecified
  #pragma clang assume_nonnull begin
#else
  #define GHOSTTY_NONNULL
  #define GHOSTTY_NULLABLE
  #define GHOSTTY_NULL_UNSPECIFIED
#endif

//-------------------------------------------------------------------
// Types

// Opaque types
typedef void* ghostty_app_t;
typedef void* ghostty_config_t;
typedef void* ghostty_surface_t;
typedef void* ghostty_inspector_t;

// All the types below are fully defined and must be kept in sync with
// their Zig counterparts. Any changes to these types MUST have an associated
// Zig change.
typedef enum {
  GHOSTTY_PLATFORM_INVALID,
  GHOSTTY_PLATFORM_MACOS,
  GHOSTTY_PLATFORM_IOS,
  GHOSTTY_PLATFORM_WINDOWS,
} ghostty_platform_e;

typedef enum {
  GHOSTTY_CLIPBOARD_STANDARD,
  GHOSTTY_CLIPBOARD_SELECTION,
  GHOSTTY_CLIPBOARD_PRIMARY,
} ghostty_clipboard_e;

// One representation of clipboard contents. The data is binary-safe with
// an explicit length; it is not necessarily null-terminated.
typedef struct {
  const char *mime;
  const char *data;
  size_t len;
} ghostty_clipboard_content_s;

// The payload for completing a clipboard read request. See
// ghostty_surface_complete_clipboard_request.
typedef struct {
  const ghostty_clipboard_content_s *GHOSTTY_NULLABLE contents;
  size_t contents_len;
  const char *const GHOSTTY_NONNULL *GHOSTTY_NULLABLE available;
  size_t available_len;
  bool confirmed;
  bool remember;
} ghostty_clipboard_complete_s;

// The payload of a clipboard read confirmation request: the would-be
// completion contents plus the information shown in the permission
// prompt. See ghostty_runtime_confirm_read_clipboard_cb.
typedef struct {
  const ghostty_clipboard_content_s *GHOSTTY_NULLABLE contents;
  size_t contents_len;
  const char *const GHOSTTY_NONNULL *GHOSTTY_NULLABLE available;
  size_t available_len;
  const char *GHOSTTY_NULLABLE name;
  bool can_remember;
} ghostty_clipboard_confirm_s;

typedef struct {
  const char *version;
  const char *version_string;
  const char *commit;
  const char *channel;
  const char *zig_version;
  const char *build_mode;
} ghostty_build_info_s;

typedef enum {
  GHOSTTY_CLIPBOARD_REQUEST_PASTE,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ,
  GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ,
  GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE,
  GHOSTTY_CLIPBOARD_REQUEST_LIST,
} ghostty_clipboard_request_e;

// apprt.ClipboardReadResult
typedef enum {
  GHOSTTY_CLIPBOARD_READ_STARTED,
  GHOSTTY_CLIPBOARD_READ_UNAVAILABLE,
  GHOSTTY_CLIPBOARD_READ_UNSUPPORTED,
} ghostty_clipboard_read_result_e;

typedef enum {
  GHOSTTY_MOUSE_RELEASE,
  GHOSTTY_MOUSE_PRESS,
} ghostty_input_mouse_state_e;

typedef enum {
  GHOSTTY_MOUSE_UNKNOWN,
  GHOSTTY_MOUSE_LEFT,
  GHOSTTY_MOUSE_RIGHT,
  GHOSTTY_MOUSE_MIDDLE,
  GHOSTTY_MOUSE_FOUR,
  GHOSTTY_MOUSE_FIVE,
  GHOSTTY_MOUSE_SIX,
  GHOSTTY_MOUSE_SEVEN,
  GHOSTTY_MOUSE_EIGHT,
  GHOSTTY_MOUSE_NINE,
  GHOSTTY_MOUSE_TEN,
  GHOSTTY_MOUSE_ELEVEN,
} ghostty_input_mouse_button_e;

typedef enum {
  GHOSTTY_MOUSE_MOMENTUM_NONE,
  GHOSTTY_MOUSE_MOMENTUM_BEGAN,
  GHOSTTY_MOUSE_MOMENTUM_STATIONARY,
  GHOSTTY_MOUSE_MOMENTUM_CHANGED,
  GHOSTTY_MOUSE_MOMENTUM_ENDED,
  GHOSTTY_MOUSE_MOMENTUM_CANCELLED,
  GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN,
} ghostty_input_mouse_momentum_e;

typedef enum {
  GHOSTTY_COLOR_SCHEME_LIGHT = 0,
  GHOSTTY_COLOR_SCHEME_DARK = 1,
} ghostty_color_scheme_e;

// What a default-file config load found. See
// ghostty_config_load_default_files.
typedef enum {
  // A config file is there and could not be read, or the load failed. The
  // config has defaults where the user's settings belong.
  GHOSTTY_CONFIG_DEFAULT_FILES_UNREADABLE = -1,
  // No config file exists at any of the default locations.
  GHOSTTY_CONFIG_DEFAULT_FILES_ABSENT = 0,
  // A config file was read. An empty one counts: it configures nothing.
  GHOSTTY_CONFIG_DEFAULT_FILES_LOADED = 1,
} ghostty_config_default_files_e;

// This is a packed struct (see src/input/mouse.zig) but the C standard
// afaik doesn't let us reliably define packed structs so we build it up
// from scratch.
typedef int ghostty_input_scroll_mods_t;

typedef enum {
  GHOSTTY_MODS_NONE = 0,
  GHOSTTY_MODS_SHIFT = 1 << 0,
  GHOSTTY_MODS_CTRL = 1 << 1,
  GHOSTTY_MODS_ALT = 1 << 2,
  GHOSTTY_MODS_SUPER = 1 << 3,
  GHOSTTY_MODS_CAPS = 1 << 4,
  GHOSTTY_MODS_NUM = 1 << 5,
  GHOSTTY_MODS_SHIFT_RIGHT = 1 << 6,
  GHOSTTY_MODS_CTRL_RIGHT = 1 << 7,
  GHOSTTY_MODS_ALT_RIGHT = 1 << 8,
  GHOSTTY_MODS_SUPER_RIGHT = 1 << 9,
} ghostty_input_mods_e;

typedef enum {
  GHOSTTY_BINDING_FLAGS_CONSUMED = 1 << 0,
  GHOSTTY_BINDING_FLAGS_ALL = 1 << 1,
  GHOSTTY_BINDING_FLAGS_GLOBAL = 1 << 2,
  GHOSTTY_BINDING_FLAGS_PERFORMABLE = 1 << 3,
} ghostty_binding_flags_e;

typedef enum {
  GHOSTTY_ACTION_RELEASE,
  GHOSTTY_ACTION_PRESS,
  GHOSTTY_ACTION_REPEAT,
} ghostty_input_action_e;

// Based on: https://www.w3.org/TR/uievents-code/
typedef enum {
  GHOSTTY_KEY_UNIDENTIFIED,

  // "Writing System Keys" § 3.1.1
  GHOSTTY_KEY_BACKQUOTE,
  GHOSTTY_KEY_BACKSLASH,
  GHOSTTY_KEY_BRACKET_LEFT,
  GHOSTTY_KEY_BRACKET_RIGHT,
  GHOSTTY_KEY_COMMA,
  GHOSTTY_KEY_DIGIT_0,
  GHOSTTY_KEY_DIGIT_1,
  GHOSTTY_KEY_DIGIT_2,
  GHOSTTY_KEY_DIGIT_3,
  GHOSTTY_KEY_DIGIT_4,
  GHOSTTY_KEY_DIGIT_5,
  GHOSTTY_KEY_DIGIT_6,
  GHOSTTY_KEY_DIGIT_7,
  GHOSTTY_KEY_DIGIT_8,
  GHOSTTY_KEY_DIGIT_9,
  GHOSTTY_KEY_EQUAL,
  GHOSTTY_KEY_INTL_BACKSLASH,
  GHOSTTY_KEY_INTL_RO,
  GHOSTTY_KEY_INTL_YEN,
  GHOSTTY_KEY_A,
  GHOSTTY_KEY_B,
  GHOSTTY_KEY_C,
  GHOSTTY_KEY_D,
  GHOSTTY_KEY_E,
  GHOSTTY_KEY_F,
  GHOSTTY_KEY_G,
  GHOSTTY_KEY_H,
  GHOSTTY_KEY_I,
  GHOSTTY_KEY_J,
  GHOSTTY_KEY_K,
  GHOSTTY_KEY_L,
  GHOSTTY_KEY_M,
  GHOSTTY_KEY_N,
  GHOSTTY_KEY_O,
  GHOSTTY_KEY_P,
  GHOSTTY_KEY_Q,
  GHOSTTY_KEY_R,
  GHOSTTY_KEY_S,
  GHOSTTY_KEY_T,
  GHOSTTY_KEY_U,
  GHOSTTY_KEY_V,
  GHOSTTY_KEY_W,
  GHOSTTY_KEY_X,
  GHOSTTY_KEY_Y,
  GHOSTTY_KEY_Z,
  GHOSTTY_KEY_MINUS,
  GHOSTTY_KEY_PERIOD,
  GHOSTTY_KEY_QUOTE,
  GHOSTTY_KEY_SEMICOLON,
  GHOSTTY_KEY_SLASH,

  // "Functional Keys" § 3.1.2
  GHOSTTY_KEY_ALT_LEFT,
  GHOSTTY_KEY_ALT_RIGHT,
  GHOSTTY_KEY_BACKSPACE,
  GHOSTTY_KEY_CAPS_LOCK,
  GHOSTTY_KEY_CONTEXT_MENU,
  GHOSTTY_KEY_CONTROL_LEFT,
  GHOSTTY_KEY_CONTROL_RIGHT,
  GHOSTTY_KEY_ENTER,
  GHOSTTY_KEY_META_LEFT,
  GHOSTTY_KEY_META_RIGHT,
  GHOSTTY_KEY_SHIFT_LEFT,
  GHOSTTY_KEY_SHIFT_RIGHT,
  GHOSTTY_KEY_SPACE,
  GHOSTTY_KEY_TAB,
  GHOSTTY_KEY_CONVERT,
  GHOSTTY_KEY_KANA_MODE,
  GHOSTTY_KEY_NON_CONVERT,

  // "Control Pad Section" § 3.2
  GHOSTTY_KEY_DELETE,
  GHOSTTY_KEY_END,
  GHOSTTY_KEY_HELP,
  GHOSTTY_KEY_HOME,
  GHOSTTY_KEY_INSERT,
  GHOSTTY_KEY_PAGE_DOWN,
  GHOSTTY_KEY_PAGE_UP,

  // "Arrow Pad Section" § 3.3
  GHOSTTY_KEY_ARROW_DOWN,
  GHOSTTY_KEY_ARROW_LEFT,
  GHOSTTY_KEY_ARROW_RIGHT,
  GHOSTTY_KEY_ARROW_UP,

  // "Numpad Section" § 3.4
  GHOSTTY_KEY_NUM_LOCK,
  GHOSTTY_KEY_NUMPAD_0,
  GHOSTTY_KEY_NUMPAD_1,
  GHOSTTY_KEY_NUMPAD_2,
  GHOSTTY_KEY_NUMPAD_3,
  GHOSTTY_KEY_NUMPAD_4,
  GHOSTTY_KEY_NUMPAD_5,
  GHOSTTY_KEY_NUMPAD_6,
  GHOSTTY_KEY_NUMPAD_7,
  GHOSTTY_KEY_NUMPAD_8,
  GHOSTTY_KEY_NUMPAD_9,
  GHOSTTY_KEY_NUMPAD_ADD,
  GHOSTTY_KEY_NUMPAD_BACKSPACE,
  GHOSTTY_KEY_NUMPAD_CLEAR,
  GHOSTTY_KEY_NUMPAD_CLEAR_ENTRY,
  GHOSTTY_KEY_NUMPAD_COMMA,
  GHOSTTY_KEY_NUMPAD_DECIMAL,
  GHOSTTY_KEY_NUMPAD_DIVIDE,
  GHOSTTY_KEY_NUMPAD_ENTER,
  GHOSTTY_KEY_NUMPAD_EQUAL,
  GHOSTTY_KEY_NUMPAD_MEMORY_ADD,
  GHOSTTY_KEY_NUMPAD_MEMORY_CLEAR,
  GHOSTTY_KEY_NUMPAD_MEMORY_RECALL,
  GHOSTTY_KEY_NUMPAD_MEMORY_STORE,
  GHOSTTY_KEY_NUMPAD_MEMORY_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_MULTIPLY,
  GHOSTTY_KEY_NUMPAD_PAREN_LEFT,
  GHOSTTY_KEY_NUMPAD_PAREN_RIGHT,
  GHOSTTY_KEY_NUMPAD_SUBTRACT,
  GHOSTTY_KEY_NUMPAD_SEPARATOR,
  GHOSTTY_KEY_NUMPAD_UP,
  GHOSTTY_KEY_NUMPAD_DOWN,
  GHOSTTY_KEY_NUMPAD_RIGHT,
  GHOSTTY_KEY_NUMPAD_LEFT,
  GHOSTTY_KEY_NUMPAD_BEGIN,
  GHOSTTY_KEY_NUMPAD_HOME,
  GHOSTTY_KEY_NUMPAD_END,
  GHOSTTY_KEY_NUMPAD_INSERT,
  GHOSTTY_KEY_NUMPAD_DELETE,
  GHOSTTY_KEY_NUMPAD_PAGE_UP,
  GHOSTTY_KEY_NUMPAD_PAGE_DOWN,

  // "Function Section" § 3.5
  GHOSTTY_KEY_ESCAPE,
  GHOSTTY_KEY_F1,
  GHOSTTY_KEY_F2,
  GHOSTTY_KEY_F3,
  GHOSTTY_KEY_F4,
  GHOSTTY_KEY_F5,
  GHOSTTY_KEY_F6,
  GHOSTTY_KEY_F7,
  GHOSTTY_KEY_F8,
  GHOSTTY_KEY_F9,
  GHOSTTY_KEY_F10,
  GHOSTTY_KEY_F11,
  GHOSTTY_KEY_F12,
  GHOSTTY_KEY_F13,
  GHOSTTY_KEY_F14,
  GHOSTTY_KEY_F15,
  GHOSTTY_KEY_F16,
  GHOSTTY_KEY_F17,
  GHOSTTY_KEY_F18,
  GHOSTTY_KEY_F19,
  GHOSTTY_KEY_F20,
  GHOSTTY_KEY_F21,
  GHOSTTY_KEY_F22,
  GHOSTTY_KEY_F23,
  GHOSTTY_KEY_F24,
  GHOSTTY_KEY_F25,
  GHOSTTY_KEY_FN,
  GHOSTTY_KEY_FN_LOCK,
  GHOSTTY_KEY_PRINT_SCREEN,
  GHOSTTY_KEY_SCROLL_LOCK,
  GHOSTTY_KEY_PAUSE,

  // "Media Keys" § 3.6
  GHOSTTY_KEY_BROWSER_BACK,
  GHOSTTY_KEY_BROWSER_FAVORITES,
  GHOSTTY_KEY_BROWSER_FORWARD,
  GHOSTTY_KEY_BROWSER_HOME,
  GHOSTTY_KEY_BROWSER_REFRESH,
  GHOSTTY_KEY_BROWSER_SEARCH,
  GHOSTTY_KEY_BROWSER_STOP,
  GHOSTTY_KEY_EJECT,
  GHOSTTY_KEY_LAUNCH_APP_1,
  GHOSTTY_KEY_LAUNCH_APP_2,
  GHOSTTY_KEY_LAUNCH_MAIL,
  GHOSTTY_KEY_MEDIA_PLAY_PAUSE,
  GHOSTTY_KEY_MEDIA_SELECT,
  GHOSTTY_KEY_MEDIA_STOP,
  GHOSTTY_KEY_MEDIA_TRACK_NEXT,
  GHOSTTY_KEY_MEDIA_TRACK_PREVIOUS,
  GHOSTTY_KEY_POWER,
  GHOSTTY_KEY_SLEEP,
  GHOSTTY_KEY_AUDIO_VOLUME_DOWN,
  GHOSTTY_KEY_AUDIO_VOLUME_MUTE,
  GHOSTTY_KEY_AUDIO_VOLUME_UP,
  GHOSTTY_KEY_WAKE_UP,

  // "Legacy, Non-standard, and Special Keys" § 3.7
  GHOSTTY_KEY_COPY,
  GHOSTTY_KEY_CUT,
  GHOSTTY_KEY_PASTE,
} ghostty_input_key_e;

typedef struct {
  ghostty_input_action_e action;
  ghostty_input_mods_e mods;
  ghostty_input_mods_e consumed_mods;
  uint32_t keycode;
  const char* GHOSTTY_NULLABLE text;
  uint32_t unshifted_codepoint;
  bool composing;
} ghostty_input_key_s;

typedef enum {
  GHOSTTY_TRIGGER_PHYSICAL,
  GHOSTTY_TRIGGER_UNICODE,
  GHOSTTY_TRIGGER_CATCH_ALL,
} ghostty_input_trigger_tag_e;

typedef union {
  ghostty_input_key_e physical;
  uint32_t unicode;
  // catch_all has no payload
} ghostty_input_trigger_key_u;

typedef struct {
  ghostty_input_trigger_tag_e tag;
  ghostty_input_trigger_key_u key;
  ghostty_input_mods_e mods;
} ghostty_input_trigger_s;

// Maximum trigger steps in a single enumerated keybind (leader sequences).
// Bindings longer than this are clamped with a logged warning. Keep in sync
// with input.Binding.keybind_max_steps (Zig) and KeybindInterop.MaxSteps (C#).
#define GHOSTTY_KEYBIND_MAX_STEPS 4

// A single parsed keybind, flattened so a leader sequence (e.g. "ctrl+k>ctrl+s")
// is one entry with multiple steps. Pointers are owned by the ghostty_config_t
// and are valid until it is freed. Produced by ghostty_config_get_keybind.
typedef struct {
  ghostty_input_trigger_s steps[GHOSTTY_KEYBIND_MAX_STEPS];
  uint32_t step_count;   // number of valid entries in steps (1 for a chord)
  const char* action;    // null-terminated action string, e.g. "new_split:right"
  uint32_t flags;        // bitfield of ghostty_binding_flags_e
} ghostty_keybind_s;

typedef struct {
  const char* action_key;
  const char* action;
  const char* title;
  const char* description;
} ghostty_command_s;

typedef enum {
  GHOSTTY_BUILD_MODE_DEBUG,
  GHOSTTY_BUILD_MODE_RELEASE_SAFE,
  GHOSTTY_BUILD_MODE_RELEASE_FAST,
  GHOSTTY_BUILD_MODE_RELEASE_SMALL,
} ghostty_build_mode_e;

typedef struct {
  ghostty_build_mode_e build_mode;
  const char* version;
  uintptr_t version_len;
} ghostty_info_s;

typedef struct {
  const char* message;
} ghostty_diagnostic_s;

typedef struct {
  const char* GHOSTTY_NULLABLE ptr;
  uintptr_t len;
  bool sentinel;
} ghostty_string_s;

typedef struct {
  double tl_px_x;
  double tl_px_y;
  uint32_t offset_start;
  uint32_t offset_len;
  const char* GHOSTTY_NULL_UNSPECIFIED text;
  uintptr_t text_len;
} ghostty_text_s;

typedef enum {
  GHOSTTY_POINT_ACTIVE,
  GHOSTTY_POINT_VIEWPORT,
  GHOSTTY_POINT_SCREEN,
  GHOSTTY_POINT_SURFACE,
} ghostty_point_tag_e;

typedef enum {
  GHOSTTY_POINT_COORD_EXACT,
  GHOSTTY_POINT_COORD_TOP_LEFT,
  GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
} ghostty_point_coord_e;

typedef struct {
  ghostty_point_tag_e tag;
  ghostty_point_coord_e coord;
  uint32_t x;
  uint32_t y;
} ghostty_point_s;

typedef struct {
  ghostty_point_s top_left;
  ghostty_point_s bottom_right;
  bool rectangle;
} ghostty_selection_s;

typedef struct {
  const char* key;
  const char* value;
} ghostty_env_var_s;

typedef struct {
  void* GHOSTTY_NULLABLE nsview;
} ghostty_platform_macos_s;

typedef struct {
  void* GHOSTTY_NULLABLE uiview;
} ghostty_platform_ios_s;

typedef struct {
  // Exactly one of the surface mode fields below should be set:
  //   - hwnd != NULL             -> HWND surface (DirectComposition)
  //   - swap_chain_panel != NULL -> SwapChainPanel surface (WinUI 3)
  //   - shared_texture.enabled   -> offscreen shared texture
  void* hwnd;
  void* swap_chain_panel;

  // Shared-texture surface configuration. When `enabled` is true and
  // both `hwnd` and `swap_chain_panel` are NULL, the renderer creates
  // an offscreen ID3D12Resource at the given initial pixel dimensions.
  // This sub-struct carries only the INITIAL configuration. Retrieve
  // the current shared handle, fence, and dimensions via
  // ghostty_surface_shared_texture().
  struct {
    bool enabled;
    uint32_t width;
    uint32_t height;
  } shared_texture;
} ghostty_platform_windows_s;

typedef union {
  ghostty_platform_macos_s macos;
  ghostty_platform_ios_s ios;
  ghostty_platform_windows_s windows;
} ghostty_platform_u;

typedef enum {
  GHOSTTY_SURFACE_CONTEXT_WINDOW = 0,
  GHOSTTY_SURFACE_CONTEXT_TAB = 1,
  GHOSTTY_SURFACE_CONTEXT_SPLIT = 2,
} ghostty_surface_context_e;

typedef struct {
  ghostty_platform_e platform_tag;
  ghostty_platform_u platform;
  void* GHOSTTY_NULLABLE userdata;
  double scale_factor;
  float font_size;
  const char* GHOSTTY_NULLABLE working_directory;
  const char* GHOSTTY_NULLABLE command;
  ghostty_env_var_s* GHOSTTY_NULLABLE env_vars;
  size_t env_var_count;
  const char* GHOSTTY_NULLABLE initial_input;
  bool wait_after_command;
  ghostty_surface_context_e context;

  // Optional per-surface custom shader override. When set (non-empty), this
  // surface's renderer uses ONLY this shader, replacing the config's
  // custom-shader list. Embedding apprts use this for shader preview UIs.
  // The string is borrowed: it must remain valid until the surface is freed
  // (same lifetime rule as working_directory / command / initial_input).
  const char* custom_shader;

  // Optional initial size in pixels, measured by the embedder before the
  // surface is created. When both are non-zero the pty starts at the grid
  // this size holds, so the shell's first view is the real size. Zero keeps
  // a placeholder size until the first ghostty_surface_set_size.
  //
  // Fields are only ever appended here, and an embedder must be rebuilt
  // against this header. A newer library reading a struct from an older
  // build sees the old tail padding as uninitialized memory (an appended
  // bool can read true by accident); a zero-initializing older embedder
  // reads zero. Rebuilding is the supported path.
  uint32_t width;
  uint32_t height;

  // The command is a one-off launch command (-e): close the surface when it
  // exits 0, keep it open on any other exit (Windows Terminal's closeOnExit
  // "graceful"). Ignored when the user set wait-after-command themselves.
  bool close_on_clean_exit;

  // The host's per-profile `restart-on-exit` opt-in. When true, the exit
  // notice offers the configured restart key (see the restart-on-exit-key
  // config) instead of the any-key close. Appended after the fields above;
  // an embedder must be rebuilt against this header.
  bool restart_on_exit;
} ghostty_surface_config_s;

typedef struct {
  uint16_t columns;
  uint16_t rows;
  uint32_t width_px;
  uint32_t height_px;
  uint32_t cell_width_px;
  uint32_t cell_height_px;
} ghostty_surface_size_s;

// Config types

// config.Path
typedef struct {
  const char* GHOSTTY_NULL_UNSPECIFIED path;
  bool optional;
} ghostty_config_path_s;

// config.Color
typedef struct {
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_config_color_s;

// config.ColorList
typedef struct {
  const ghostty_config_color_s* GHOSTTY_NULL_UNSPECIFIED colors;
  size_t len;
} ghostty_config_color_list_s;

// config.RepeatableCommand
typedef struct {
  const ghostty_command_s* GHOSTTY_NULL_UNSPECIFIED commands;
  size_t len;
} ghostty_config_command_list_s;

// config.Palette
typedef struct {
  ghostty_config_color_s colors[256];
} ghostty_config_palette_s;

// config.QuickTerminalSize
typedef enum {
  GHOSTTY_QUICK_TERMINAL_SIZE_NONE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PERCENTAGE,
  GHOSTTY_QUICK_TERMINAL_SIZE_PIXELS,
} ghostty_quick_terminal_size_tag_e;

typedef union {
  float percentage;
  uint32_t pixels;
} ghostty_quick_terminal_size_value_u;

typedef struct {
  ghostty_quick_terminal_size_tag_e tag;
  ghostty_quick_terminal_size_value_u value;
} ghostty_quick_terminal_size_s;

typedef struct {
  ghostty_quick_terminal_size_s primary;
  ghostty_quick_terminal_size_s secondary;
} ghostty_config_quick_terminal_size_s;

// config.Fullscreen
typedef enum {
  GHOSTTY_CONFIG_FULLSCREEN_FALSE,
  GHOSTTY_CONFIG_FULLSCREEN_TRUE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_CONFIG_FULLSCREEN_NON_NATIVE_PADDED_NOTCH,
} ghostty_config_fullscreen_e;

// apprt.Target.Key
typedef enum {
  GHOSTTY_TARGET_APP,
  GHOSTTY_TARGET_SURFACE,
} ghostty_target_tag_e;

typedef union {
  ghostty_surface_t GHOSTTY_NULLABLE surface;
} ghostty_target_u;

typedef struct {
  ghostty_target_tag_e tag;
  ghostty_target_u target;
} ghostty_target_s;

// apprt.action.SplitDirection
typedef enum {
  GHOSTTY_SPLIT_DIRECTION_RIGHT,
  GHOSTTY_SPLIT_DIRECTION_DOWN,
  GHOSTTY_SPLIT_DIRECTION_LEFT,
  GHOSTTY_SPLIT_DIRECTION_UP,
} ghostty_action_split_direction_e;

// apprt.action.GotoSplit
typedef enum {
  GHOSTTY_GOTO_SPLIT_PREVIOUS,
  GHOSTTY_GOTO_SPLIT_NEXT,
  GHOSTTY_GOTO_SPLIT_UP,
  GHOSTTY_GOTO_SPLIT_LEFT,
  GHOSTTY_GOTO_SPLIT_DOWN,
  GHOSTTY_GOTO_SPLIT_RIGHT,
} ghostty_action_goto_split_e;

// apprt.action.GotoWindow
typedef enum {
  GHOSTTY_GOTO_WINDOW_PREVIOUS,
  GHOSTTY_GOTO_WINDOW_NEXT,
} ghostty_action_goto_window_e;

// apprt.action.ResizeSplit.Direction
typedef enum {
  GHOSTTY_RESIZE_SPLIT_UP,
  GHOSTTY_RESIZE_SPLIT_DOWN,
  GHOSTTY_RESIZE_SPLIT_LEFT,
  GHOSTTY_RESIZE_SPLIT_RIGHT,
} ghostty_action_resize_split_direction_e;

// apprt.action.ResizeSplit
typedef struct {
  uint16_t amount;
  ghostty_action_resize_split_direction_e direction;
} ghostty_action_resize_split_s;

// apprt.action.MoveTab
typedef struct {
  ssize_t amount;
} ghostty_action_move_tab_s;

// apprt.action.MoveGroup
typedef struct {
  ssize_t amount;
} ghostty_action_move_group_s;

// apprt.action.GotoTab
typedef enum {
  GHOSTTY_GOTO_TAB_PREVIOUS = -1,
  GHOSTTY_GOTO_TAB_NEXT = -2,
  GHOSTTY_GOTO_TAB_LAST = -3,
} ghostty_action_goto_tab_e;

// apprt.action.Fullscreen
typedef enum {
  GHOSTTY_FULLSCREEN_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_VISIBLE_MENU,
  GHOSTTY_FULLSCREEN_MACOS_NON_NATIVE_PADDED_NOTCH,
} ghostty_action_fullscreen_e;

// apprt.action.FloatWindow
typedef enum {
  GHOSTTY_FLOAT_WINDOW_ON,
  GHOSTTY_FLOAT_WINDOW_OFF,
  GHOSTTY_FLOAT_WINDOW_TOGGLE,
} ghostty_action_float_window_e;

// apprt.action.SecureInput
typedef enum {
  GHOSTTY_SECURE_INPUT_ON,
  GHOSTTY_SECURE_INPUT_OFF,
  GHOSTTY_SECURE_INPUT_TOGGLE,
} ghostty_action_secure_input_e;

// apprt.action.Inspector
typedef enum {
  GHOSTTY_INSPECTOR_TOGGLE,
  GHOSTTY_INSPECTOR_SHOW,
  GHOSTTY_INSPECTOR_HIDE,
} ghostty_action_inspector_e;

// apprt.action.ExportTerminalIO.C
typedef struct {
  const char* contents;
  size_t len;
} ghostty_action_export_terminal_io_s;

// apprt.action.QuitTimer
typedef enum {
  GHOSTTY_QUIT_TIMER_START,
  GHOSTTY_QUIT_TIMER_STOP,
} ghostty_action_quit_timer_e;

// apprt.action.Readonly
typedef enum {
  GHOSTTY_READONLY_OFF,
  GHOSTTY_READONLY_ON,
} ghostty_action_readonly_e;

// apprt.action.DesktopNotification.C
typedef struct {
  const char* title;
  const char* body;
} ghostty_action_desktop_notification_s;

// apprt.action.SetTitle.C
typedef struct {
  const char* title;
} ghostty_action_set_title_s;

// apprt.action.PromptTitle
typedef enum {
  GHOSTTY_PROMPT_TITLE_SURFACE,
  GHOSTTY_PROMPT_TITLE_TAB,
  GHOSTTY_PROMPT_TITLE_WINDOW,
} ghostty_action_prompt_title_e;

// apprt.action.Pwd.C
typedef struct {
  const char* pwd;
} ghostty_action_pwd_s;

// apprt.action.OpenConfig
typedef enum {
  // Open the config in the OS default editor.
  GHOSTTY_ACTION_OPEN_CONFIG_OS_OPEN,
  // Open the config in a new window using $EDITOR or $VISUAL
  GHOSTTY_ACTION_OPEN_CONFIG_NEW_WINDOW,
} ghostty_action_open_config_e;

// terminal.MouseShape
typedef enum {
  GHOSTTY_MOUSE_SHAPE_DEFAULT,
  GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU,
  GHOSTTY_MOUSE_SHAPE_HELP,
  GHOSTTY_MOUSE_SHAPE_POINTER,
  GHOSTTY_MOUSE_SHAPE_PROGRESS,
  GHOSTTY_MOUSE_SHAPE_WAIT,
  GHOSTTY_MOUSE_SHAPE_CELL,
  GHOSTTY_MOUSE_SHAPE_CROSSHAIR,
  GHOSTTY_MOUSE_SHAPE_TEXT,
  GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT,
  GHOSTTY_MOUSE_SHAPE_ALIAS,
  GHOSTTY_MOUSE_SHAPE_COPY,
  GHOSTTY_MOUSE_SHAPE_MOVE,
  GHOSTTY_MOUSE_SHAPE_NO_DROP,
  GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED,
  GHOSTTY_MOUSE_SHAPE_GRAB,
  GHOSTTY_MOUSE_SHAPE_GRABBING,
  GHOSTTY_MOUSE_SHAPE_ALL_SCROLL,
  GHOSTTY_MOUSE_SHAPE_COL_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ROW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_N_RESIZE,
  GHOSTTY_MOUSE_SHAPE_E_RESIZE,
  GHOSTTY_MOUSE_SHAPE_S_RESIZE,
  GHOSTTY_MOUSE_SHAPE_W_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_SW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_EW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NS_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NESW_RESIZE,
  GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE,
  GHOSTTY_MOUSE_SHAPE_ZOOM_IN,
  GHOSTTY_MOUSE_SHAPE_ZOOM_OUT,
} ghostty_action_mouse_shape_e;

// apprt.action.MouseVisibility
typedef enum {
  GHOSTTY_MOUSE_VISIBLE,
  GHOSTTY_MOUSE_HIDDEN,
} ghostty_action_mouse_visibility_e;

// apprt.action.MouseOverLink
typedef struct {
  const char* url;
  size_t len;
} ghostty_action_mouse_over_link_s;

// apprt.action.SizeLimit
typedef struct {
  uint32_t min_width;
  uint32_t min_height;
  uint32_t max_width;
  uint32_t max_height;
} ghostty_action_size_limit_s;

// apprt.action.InitialSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_initial_size_s;

// apprt.action.ResizeWindow
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_resize_window_s;

// apprt.action.CellSize
typedef struct {
  uint32_t width;
  uint32_t height;
} ghostty_action_cell_size_s;

// renderer.Health
typedef enum {
  GHOSTTY_RENDERER_HEALTH_HEALTHY,
  GHOSTTY_RENDERER_HEALTH_UNHEALTHY,
  GHOSTTY_RENDERER_HEALTH_ABANDONED,
} ghostty_action_renderer_health_e;

// renderer.CustomShaderFailure
typedef enum {
  GHOSTTY_CUSTOM_SHADER_FAILURE_LOAD_FAILED,
  GHOSTTY_CUSTOM_SHADER_FAILURE_COMPILER_UNAVAILABLE,
  GHOSTTY_CUSTOM_SHADER_FAILURE_COMPILE_FAILED,
  GHOSTTY_CUSTOM_SHADER_FAILURE_PIPELINE_FAILED,
} ghostty_action_custom_shader_failure_e;

// apprt.action.KeySequence
typedef struct {
  bool active;
  ghostty_input_trigger_s trigger;
} ghostty_action_key_sequence_s;

// apprt.action.KeyTable.Tag
typedef enum {
  GHOSTTY_KEY_TABLE_ACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE,
  GHOSTTY_KEY_TABLE_DEACTIVATE_ALL,
} ghostty_action_key_table_tag_e;

// apprt.action.KeyTable.CValue
typedef union {
  struct {
    const char *name;
    size_t len;
  } activate;
} ghostty_action_key_table_u;

// apprt.action.KeyTable.C
typedef struct {
  ghostty_action_key_table_tag_e tag;
  ghostty_action_key_table_u value;
} ghostty_action_key_table_s;

// apprt.action.ColorKind
typedef enum {
  GHOSTTY_ACTION_COLOR_KIND_FOREGROUND = -1,
  GHOSTTY_ACTION_COLOR_KIND_BACKGROUND = -2,
  GHOSTTY_ACTION_COLOR_KIND_CURSOR = -3,
} ghostty_action_color_kind_e;

// apprt.action.ColorChange
typedef struct {
  ghostty_action_color_kind_e kind;
  uint8_t r;
  uint8_t g;
  uint8_t b;
} ghostty_action_color_change_s;

// apprt.action.ConfigChange
typedef struct {
  ghostty_config_t config;
} ghostty_action_config_change_s;

// apprt.action.ReloadConfig
typedef struct {
  bool soft;
} ghostty_action_reload_config_s;

// apprt.action.WindowTheme
typedef enum {
  GHOSTTY_ACTION_WINDOW_THEME_CONFIG,
  GHOSTTY_ACTION_WINDOW_THEME_SYSTEM,
  GHOSTTY_ACTION_WINDOW_THEME_LIGHT,
  GHOSTTY_ACTION_WINDOW_THEME_DARK,
} ghostty_action_window_theme_e;

// apprt.action.OpenUrlKind
typedef enum {
  GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN,
  GHOSTTY_ACTION_OPEN_URL_KIND_TEXT,
  GHOSTTY_ACTION_OPEN_URL_KIND_HTML,
  GHOSTTY_ACTION_OPEN_URL_KIND_OSC8,
} ghostty_action_open_url_kind_e;

// apprt.action.OpenUrl.C
typedef struct {
  ghostty_action_open_url_kind_e kind;
  const char* url;
  uintptr_t len;
} ghostty_action_open_url_s;

// apprt.action.CloseTabMode
typedef enum {
  GHOSTTY_ACTION_CLOSE_TAB_MODE_THIS,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_OTHER,
  GHOSTTY_ACTION_CLOSE_TAB_MODE_RIGHT,
} ghostty_action_close_tab_mode_e;

// apprt.surface.Message.ChildExited
typedef struct {
  uint32_t exit_code;
  uint64_t timetime_ms;
} ghostty_surface_message_childexited_s;

// terminal.osc.Command.ProgressReport.State
typedef enum {
  GHOSTTY_PROGRESS_STATE_REMOVE,
  GHOSTTY_PROGRESS_STATE_SET,
  GHOSTTY_PROGRESS_STATE_ERROR,
  GHOSTTY_PROGRESS_STATE_INDETERMINATE,
  GHOSTTY_PROGRESS_STATE_PAUSE,
} ghostty_action_progress_report_state_e;

// terminal.osc.Command.ProgressReport.C
typedef struct {
  ghostty_action_progress_report_state_e state;
  // -1 if no progress was reported, otherwise 0-100 indicating percent
  // completeness.
  int8_t progress;
} ghostty_action_progress_report_s;

// apprt.action.ProgramStatus.Event
typedef enum {
  GHOSTTY_ACTION_PROGRAM_STATUS_EVENT_REPORT,
  GHOSTTY_ACTION_PROGRAM_STATUS_EVENT_RESET,
  GHOSTTY_ACTION_PROGRAM_STATUS_EVENT_PROMPT_START,
} ghostty_action_program_status_event_e;

// apprt.action.ProgramStatus.State
typedef enum {
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_IDLE,
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_WORKING,
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_DONE,
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_BLOCKED,
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_ERROR,
  GHOSTTY_ACTION_PROGRAM_STATUS_STATE_CLEAR,
} ghostty_action_program_status_state_e;

// apprt.action.ProgramStatus.Kind
typedef enum {
  GHOSTTY_ACTION_PROGRAM_STATUS_KIND_NONE,
  GHOSTTY_ACTION_PROGRAM_STATUS_KIND_PERMISSION,
  GHOSTTY_ACTION_PROGRAM_STATUS_KIND_QUESTION,
  GHOSTTY_ACTION_PROGRAM_STATUS_KIND_AUTH,
} ghostty_action_program_status_kind_e;

// apprt.action.ProgramStatus.Report. One validated OSC 7501 report. Text the
// program did not send has len 0. Every pointer is borrowed for the duration
// of the action callback. title and message are decoded UTF-8 with no
// control characters, but untrusted.
typedef struct {
  ghostty_action_program_status_state_e state;
  ghostty_action_program_status_kind_e kind;
  // -1 if absent (indeterminate), otherwise 0-100.
  int8_t progress;
  const char* id;
  uintptr_t id_len;
  const char* app;
  uintptr_t app_len;
  const char* title;
  uintptr_t title_len;
  const char* message;
  uintptr_t message_len;
} ghostty_action_program_status_report_s;

// apprt.action.ProgramStatus.C. Only performed after
// ghostty_app_set_program_status(app, true). `report` is set for
// GHOSTTY_ACTION_PROGRAM_STATUS_EVENT_REPORT and NULL otherwise.
typedef struct {
  ghostty_action_program_status_event_e event;
  // The surface's desktop-notifications setting. An apprt that turns a
  // report into a desktop notification honours it, as the core does for
  // OSC 9 and 777.
  bool desktop_notifications;
  const ghostty_action_program_status_report_s* report;
} ghostty_action_program_status_s;

// apprt.action.CommandFinished.C
typedef struct {
  // -1 if no exit code was reported, otherwise 0-255
  int16_t exit_code;
  // number of nanoseconds that command was running for
  uint64_t duration;
} ghostty_action_command_finished_s;

// apprt.action.StartSearch.C
typedef struct {
  const char* needle;
} ghostty_action_start_search_s;

// apprt.action.SearchTotal
typedef struct {
  ssize_t total;
} ghostty_action_search_total_s;

// apprt.action.SearchSelected
typedef struct {
  ssize_t selected;
} ghostty_action_search_selected_s;

// terminal.Scrollbar
typedef struct {
  uint64_t total;
  uint64_t offset;
  uint64_t len;
} ghostty_action_scrollbar_s;

// apprt.Action.Key
typedef enum {
  GHOSTTY_ACTION_QUIT,
  GHOSTTY_ACTION_NEW_WINDOW,
  GHOSTTY_ACTION_NEW_TAB,
  GHOSTTY_ACTION_CLOSE_TAB,
  GHOSTTY_ACTION_NEW_SPLIT,
  GHOSTTY_ACTION_CLOSE_ALL_WINDOWS,
  GHOSTTY_ACTION_TOGGLE_MAXIMIZE,
  GHOSTTY_ACTION_TOGGLE_FULLSCREEN,
  GHOSTTY_ACTION_TOGGLE_TAB_OVERVIEW,
  GHOSTTY_ACTION_TOGGLE_WINDOW_DECORATIONS,
  GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL,
  GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE,
  GHOSTTY_ACTION_TOGGLE_VISIBILITY,
  GHOSTTY_ACTION_TOGGLE_BACKGROUND_OPACITY,
  GHOSTTY_ACTION_MOVE_TAB,
  GHOSTTY_ACTION_GOTO_TAB,
  GHOSTTY_ACTION_GOTO_SPLIT,
  GHOSTTY_ACTION_GOTO_WINDOW,
  GHOSTTY_ACTION_RESIZE_SPLIT,
  GHOSTTY_ACTION_EQUALIZE_SPLITS,
  GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM,
  GHOSTTY_ACTION_PRESENT_TERMINAL,
  GHOSTTY_ACTION_SIZE_LIMIT,
  GHOSTTY_ACTION_RESET_WINDOW_SIZE,
  GHOSTTY_ACTION_INITIAL_SIZE,
  GHOSTTY_ACTION_CELL_SIZE,
  GHOSTTY_ACTION_SCROLLBAR,
  GHOSTTY_ACTION_RENDER,
  GHOSTTY_ACTION_INSPECTOR,
  GHOSTTY_ACTION_SHOW_GTK_INSPECTOR,
  GHOSTTY_ACTION_RENDER_INSPECTOR,
  GHOSTTY_ACTION_EXPORT_TERMINAL_IO,
  GHOSTTY_ACTION_DESKTOP_NOTIFICATION,
  GHOSTTY_ACTION_SET_TITLE,
  GHOSTTY_ACTION_SET_TAB_TITLE,
  GHOSTTY_ACTION_SET_WINDOW_TITLE,
  GHOSTTY_ACTION_PROMPT_TITLE,
  GHOSTTY_ACTION_PWD,
  GHOSTTY_ACTION_MOUSE_SHAPE,
  GHOSTTY_ACTION_MOUSE_VISIBILITY,
  GHOSTTY_ACTION_MOUSE_OVER_LINK,
  GHOSTTY_ACTION_RENDERER_HEALTH,
  GHOSTTY_ACTION_OPEN_CONFIG,
  GHOSTTY_ACTION_QUIT_TIMER,
  GHOSTTY_ACTION_FLOAT_WINDOW,
  GHOSTTY_ACTION_SECURE_INPUT,
  GHOSTTY_ACTION_KEY_SEQUENCE,
  GHOSTTY_ACTION_KEY_TABLE,
  GHOSTTY_ACTION_COLOR_CHANGE,
  GHOSTTY_ACTION_RELOAD_CONFIG,
  GHOSTTY_ACTION_CONFIG_CHANGE,
  GHOSTTY_ACTION_CLOSE_WINDOW,
  GHOSTTY_ACTION_RING_BELL,
  GHOSTTY_ACTION_SELECTION_CHANGED,
  GHOSTTY_ACTION_UNDO,
  GHOSTTY_ACTION_REDO,
  GHOSTTY_ACTION_CHECK_FOR_UPDATES,
  GHOSTTY_ACTION_OPEN_URL,
  GHOSTTY_ACTION_SHOW_CHILD_EXITED,
  GHOSTTY_ACTION_PROGRESS_REPORT,
  GHOSTTY_ACTION_SHOW_ON_SCREEN_KEYBOARD,
  GHOSTTY_ACTION_COMMAND_FINISHED,
  GHOSTTY_ACTION_START_SEARCH,
  GHOSTTY_ACTION_END_SEARCH,
  GHOSTTY_ACTION_SEARCH_TOTAL,
  GHOSTTY_ACTION_SEARCH_SELECTED,
  GHOSTTY_ACTION_READONLY,
  GHOSTTY_ACTION_COPY_TITLE_TO_CLIPBOARD,
  GHOSTTY_ACTION_MOVE_TAB_TO_NEW_WINDOW,
  GHOSTTY_ACTION_PROMPT_READY,
  GHOSTTY_ACTION_FIRST_RENDER,
  GHOSTTY_ACTION_CUSTOM_SHADER_FAILED,
  // Windows-apprt tab-shell actions. Appended so every upstream
  // ordinal stays stable; keep in sync with apprt.action.Action.Key.
  GHOSTTY_ACTION_PIN_TAB,
  GHOSTTY_ACTION_UNPIN_TAB,
  GHOSTTY_ACTION_MOVE_GROUP,
  GHOSTTY_ACTION_PROGRAM_STATUS,

  GHOSTTY_ACTION_RESIZE_WINDOW,
  GHOSTTY_ACTION_SET_WINDOW_THEME,
} ghostty_action_tag_e;

typedef union {
  ghostty_action_split_direction_e new_split;
  ghostty_action_fullscreen_e toggle_fullscreen;
  ghostty_action_move_tab_s move_tab;
  ghostty_action_move_group_s move_group;
  ghostty_action_goto_tab_e goto_tab;
  ghostty_action_goto_split_e goto_split;
  ghostty_action_goto_window_e goto_window;
  ghostty_action_resize_split_s resize_split;
  ghostty_action_size_limit_s size_limit;
  ghostty_action_initial_size_s initial_size;
  ghostty_action_resize_window_s resize_window;
  ghostty_action_cell_size_s cell_size;
  ghostty_action_scrollbar_s scrollbar;
  ghostty_action_inspector_e inspector;
  ghostty_action_export_terminal_io_s export_terminal_io;
  ghostty_action_desktop_notification_s desktop_notification;
  ghostty_action_set_title_s set_title;
  ghostty_action_set_title_s set_tab_title;
  ghostty_action_prompt_title_e prompt_title;
  ghostty_action_pwd_s pwd;
  ghostty_action_mouse_shape_e mouse_shape;
  ghostty_action_mouse_visibility_e mouse_visibility;
  ghostty_action_mouse_over_link_s mouse_over_link;
  ghostty_action_renderer_health_e renderer_health;
  ghostty_action_custom_shader_failure_e custom_shader_failed;
  ghostty_action_quit_timer_e quit_timer;
  ghostty_action_float_window_e float_window;
  ghostty_action_secure_input_e secure_input;
  ghostty_action_key_sequence_s key_sequence;
  ghostty_action_key_table_s key_table;
  ghostty_action_color_change_s color_change;
  ghostty_action_reload_config_s reload_config;
  ghostty_action_config_change_s config_change;
  ghostty_action_open_url_s open_url;
  ghostty_action_close_tab_mode_e close_tab_mode;
  ghostty_surface_message_childexited_s child_exited;
  ghostty_action_progress_report_s progress_report;
  ghostty_action_command_finished_s command_finished;
  ghostty_action_start_search_s start_search;
  ghostty_action_search_total_s search_total;
  ghostty_action_search_selected_s search_selected;
  ghostty_action_readonly_e readonly;
  ghostty_action_open_config_e open_config;
  ghostty_action_program_status_s program_status;
  ghostty_action_window_theme_e set_window_theme;
} ghostty_action_u;

typedef struct {
  ghostty_action_tag_e tag;
  ghostty_action_u action;
} ghostty_action_s;

typedef void (*ghostty_runtime_wakeup_cb)(void* GHOSTTY_NULLABLE);
typedef ghostty_clipboard_read_result_e (*ghostty_runtime_read_clipboard_cb)(
    void* GHOSTTY_NULLABLE,
    ghostty_clipboard_e,
    void*,
    const char* const GHOSTTY_NONNULL* GHOSTTY_NONNULL,
    size_t,
    bool);
typedef void (*ghostty_runtime_confirm_read_clipboard_cb)(
    void* GHOSTTY_NULLABLE,
    const ghostty_clipboard_confirm_s*,
    void*,
    ghostty_clipboard_request_e);
typedef void (*ghostty_runtime_write_clipboard_cb)(void* GHOSTTY_NULLABLE,
                                                   ghostty_clipboard_e,
                                                   const ghostty_clipboard_content_s*,
                                                   size_t,
                                                   bool);
typedef void (*ghostty_runtime_close_surface_cb)(void* GHOSTTY_NULLABLE, bool);
typedef bool (*ghostty_runtime_action_cb)(ghostty_app_t,
                                          ghostty_target_s,
                                          ghostty_action_s);

typedef struct {
  void* GHOSTTY_NULLABLE userdata;
  bool supports_selection_clipboard;
  ghostty_runtime_wakeup_cb wakeup_cb;
  ghostty_runtime_action_cb action_cb;
  ghostty_runtime_read_clipboard_cb read_clipboard_cb;
  ghostty_runtime_confirm_read_clipboard_cb confirm_read_clipboard_cb;
  ghostty_runtime_write_clipboard_cb write_clipboard_cb;
  ghostty_runtime_close_surface_cb GHOSTTY_NULLABLE close_surface_cb;
} ghostty_runtime_config_s;

// apprt.ipc.Target.Key
typedef enum {
  GHOSTTY_IPC_TARGET_CLASS,
  GHOSTTY_IPC_TARGET_DETECT,
} ghostty_ipc_target_tag_e;

typedef union {
  char *GHOSTTY_NULLABLE klass;
} ghostty_ipc_target_u;

typedef struct {
  ghostty_ipc_target_tag_e tag;
  ghostty_ipc_target_u target;
} chostty_ipc_target_s;

// apprt.ipc.Action.NewWindow
typedef struct {
  // This should be a null terminated list of strings.
  const char *GHOSTTY_NULLABLE *GHOSTTY_NULLABLE arguments;
} ghostty_ipc_action_new_window_s;

typedef union {
  ghostty_ipc_action_new_window_s new_window;
} ghostty_ipc_action_u;

// apprt.ipc.Action.Key
typedef enum {
  GHOSTTY_IPC_ACTION_NEW_WINDOW,
  GHOSTTY_IPC_ACTION_NEW_TAB,
  GHOSTTY_IPC_ACTION_TOGGLE_QUICK_TERMINAL,
} ghostty_ipc_action_tag_e;

//-------------------------------------------------------------------
// Published API

GHOSTTY_API int ghostty_init(uintptr_t, char* GHOSTTY_NULLABLE* GHOSTTY_NONNULL);

#ifdef _WIN32
// Windows args are a WTF-16 command line, which char** above cannot
// represent, so ghostty_init ignores argv there and uses the process
// command line. Pass the command line explicitly with this instead.
// Length is in UTF-16 code units. The buffer is borrowed and must
// outlive the process's use of the args.
GHOSTTY_API int ghostty_init_wide(const uint16_t*, uintptr_t);
#endif
// Block until the crash reporter's handler is installed, or until the
// timeout elapses. Returns whether it is armed.
//
// sentry_init runs on a background thread, so returning from ghostty_init
// does not mean a crash raised now would be captured. Anything that means to
// provoke a crash and watch it be reported has to wait for this, and cannot
// infer it from the database directory appearing: that is created during
// init, before the handler exists, and it outlives the process.
GHOSTTY_API bool ghostty_crash_wait_ready(uint32_t);
GHOSTTY_API void ghostty_cli_try_action(void);
GHOSTTY_API void ghostty_build_info(ghostty_build_info_s *out);
GHOSTTY_API ghostty_info_s ghostty_info(void);
GHOSTTY_API const char* ghostty_translate(const char*);
GHOSTTY_API void ghostty_string_free(ghostty_string_s);

GHOSTTY_API ghostty_config_t GHOSTTY_NULLABLE ghostty_config_new();
GHOSTTY_API void ghostty_config_free(ghostty_config_t GHOSTTY_NULLABLE);
GHOSTTY_API ghostty_config_t GHOSTTY_NULLABLE ghostty_config_clone(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_cli_args(ghostty_config_t);
GHOSTTY_API void ghostty_config_load_file(ghostty_config_t, const char*);
// Reads only, and says what it found. Anything but LOADED means the user's
// settings are not in this config, which is what lets a caller rebuilding a
// running app's config keep the one it has instead of dropping every
// setting to its default.
//
// The second argument, when not NULL, receives how many of the default
// configuration files exist, readable or not. There is more than one default
// location and they are layered, so LOADED on its own does not mean this
// config is the user's: the file being saved can be the one that is missing
// while another still reads. Comparing this count with the one from the load
// a caller last applied is what sees that.
//
// The third argument, when not NULL, receives how many of those reads
// answered empty: the file is there and zero bytes. An editor saving the
// file in place passes through a moment where it is exactly that, and a
// load landing there describes a configuration that asks for nothing. A
// caller rebuilding a running app's config holds such a load for a bit and
// applies it only once it has been seen empty several looks running, so a
// file emptied on purpose still takes its effect.
GHOSTTY_API ghostty_config_default_files_e
ghostty_config_load_default_files(ghostty_config_t, int*, int*);
// Write the starter config file, for a first run only: a caller that just
// got ABSENT from a load at startup. Returns true if it was written. It
// refuses to overwrite, because an editor's atomic save leaves the config
// file absent for the length of the swap and a create in that gap would
// otherwise land on top of the save.
GHOSTTY_API bool ghostty_config_create_default_file(void);
GHOSTTY_API void ghostty_config_load_recursive_files(ghostty_config_t);
// Must be called before ghostty_config_finalize. Returns false if it was
// not, or if the scheme is out of range, in which case nothing changed.
GHOSTTY_API bool ghostty_config_set_color_scheme(ghostty_config_t,
                                                 ghostty_color_scheme_e);
GHOSTTY_API bool ghostty_config_theme_is_builtin(ghostty_config_t);
// Whether the user's own config wrote `foreground`, as opposed to the value
// coming from a theme or the compile-time default. The contrast floor leaves
// an explicit value alone.
GHOSTTY_API bool ghostty_config_foreground_is_explicit(ghostty_config_t);
// Static storage: do NOT pass the result to ghostty_string_free. The ptr is
// NULL on a build with no built-in theme.
GHOSTTY_API ghostty_string_s ghostty_config_builtin_theme(ghostty_color_scheme_e);
GHOSTTY_API void ghostty_config_finalize(ghostty_config_t);
GHOSTTY_API bool ghostty_config_get(ghostty_config_t, void*, const char*, uintptr_t);
// The `command` the user set, as one string; empty when unset or when
// finalize only defaulted it. Always allocated when non-empty: free with
// ghostty_string_free. When the out bool is given it reports a `direct:`
// command, returned as its argv quoted by the Windows command-line rules.
GHOSTTY_API ghostty_string_s ghostty_config_command(ghostty_config_t, bool*);
// The `initial-command` key (or `-e`), in the same forms; empty when unset.
// Free with ghostty_string_free.
GHOSTTY_API ghostty_string_s ghostty_config_initial_command(ghostty_config_t, bool*);
GHOSTTY_API ghostty_input_trigger_s ghostty_config_trigger(ghostty_config_t,
                                                              const char*,
                                                              uintptr_t);
GHOSTTY_API bool ghostty_config_key_is_binding(ghostty_config_t, ghostty_input_key_s);
GHOSTTY_API uint32_t ghostty_config_diagnostics_count(ghostty_config_t);
GHOSTTY_API ghostty_diagnostic_s ghostty_config_get_diagnostic(ghostty_config_t, uint32_t);
GHOSTTY_API uint32_t ghostty_config_keybinds_count(ghostty_config_t);
GHOSTTY_API ghostty_keybind_s ghostty_config_get_keybind(ghostty_config_t, uint32_t);
GHOSTTY_API ghostty_string_s ghostty_config_open_path(void);

GHOSTTY_API ghostty_app_t GHOSTTY_NULLABLE ghostty_app_new(const ghostty_runtime_config_s*,
                                             ghostty_config_t);
GHOSTTY_API void ghostty_app_free(ghostty_app_t);
GHOSTTY_API void ghostty_app_tick(ghostty_app_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_app_userdata(ghostty_app_t);
GHOSTTY_API void ghostty_app_set_focus(ghostty_app_t, bool);
// Opt in to the program status protocol (OSC 7501). While on, every surface
// answers the `OSC 7501 ; ?` support query and performs
// GHOSTTY_ACTION_PROGRAM_STATUS. Off by default: an embedder that does not
// act on reports must not claim support. Process-wide; the app may be NULL.
GHOSTTY_API void ghostty_app_set_program_status(ghostty_app_t, bool);
GHOSTTY_API bool ghostty_app_key(ghostty_app_t, ghostty_input_key_s);
GHOSTTY_API void ghostty_app_keyboard_changed(ghostty_app_t);
GHOSTTY_API void ghostty_app_open_config(ghostty_app_t);
GHOSTTY_API void ghostty_app_update_config(ghostty_app_t, ghostty_config_t);
GHOSTTY_API bool ghostty_app_needs_confirm_quit(ghostty_app_t);
GHOSTTY_API bool ghostty_app_has_global_keybinds(ghostty_app_t);
GHOSTTY_API void ghostty_app_set_color_scheme(ghostty_app_t, ghostty_color_scheme_e);

GHOSTTY_API ghostty_surface_config_s ghostty_surface_config_new();

GHOSTTY_API ghostty_surface_t GHOSTTY_NULLABLE ghostty_surface_new(ghostty_app_t,
                                                     const ghostty_surface_config_s*);
GHOSTTY_API void ghostty_surface_free(ghostty_surface_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_surface_userdata(ghostty_surface_t);
GHOSTTY_API ghostty_app_t ghostty_surface_app(ghostty_surface_t);
// The working_directory of the returned config is allocated for the caller,
// which releases it with ghostty_surface_free_inherited_config. Every call
// returns its own copy and no call invalidates an earlier one, so a config
// stays valid until you free it, including after the surface it came from
// has been freed.
GHOSTTY_API ghostty_surface_config_s ghostty_surface_inherited_config(ghostty_surface_t, ghostty_surface_context_e);
// Release the memory owned by a config from ghostty_surface_inherited_config.
// The freed fields are cleared, so calling this twice on the same config is
// safe, as is calling it on a config that carries no working directory.
GHOSTTY_API void ghostty_surface_free_inherited_config(ghostty_surface_config_s*);
GHOSTTY_API void ghostty_surface_update_config(ghostty_surface_t, ghostty_config_t);
GHOSTTY_API bool ghostty_surface_needs_confirm_quit(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_process_exited(ghostty_surface_t);
// Whether this key event would restart the surface's armed exit offer:
// the same predicate ghostty_surface_key applies, over the same
// ghostty_input_key_s. An embedder that dispatches its own app-level
// chords must ask this before consuming one and forward a true answer to
// ghostty_surface_key, or its exit notice would name a key the app eats.
// False when no offer is armed (the pane is alive, or it exited without
// the profile's restart-on-exit opt-in, or the exit was abnormal).
GHOSTTY_API bool ghostty_surface_restart_offer_key(ghostty_surface_t,
                                                   const ghostty_input_key_s*);
GHOSTTY_API void ghostty_surface_refresh(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_draw(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_content_scale(ghostty_surface_t, double, double);
GHOSTTY_API void ghostty_surface_set_focus(ghostty_surface_t, bool);
GHOSTTY_API void ghostty_surface_set_occlusion(ghostty_surface_t, bool);
GHOSTTY_API void ghostty_surface_set_idle(ghostty_surface_t, bool);
GHOSTTY_API bool ghostty_surface_go_dormant(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_is_dormant(ghostty_surface_t);
// Scrollback compression statistics for the surface's primary screen:
// total pages, how many are compressed, the raw/encoded byte split, and
// the compression activity serial (the scheduler's arming input: it
// compresses only when the serial stops moving). Observes the idle shed
// as a terminal fact rather than a process-wide memory delta. All six
// out parameters are written on return.
GHOSTTY_API void ghostty_surface_memory_stats(
    ghostty_surface_t,
    uint64_t* out_total_pages,
    uint64_t* out_compressed_pages,
    uint64_t* out_resident_raw_bytes,
    uint64_t* out_decommitted_raw_bytes,
    uint64_t* out_encoded_bytes,
    uint64_t* out_activity_serial);
GHOSTTY_API void ghostty_surface_set_size(ghostty_surface_t, uint32_t, uint32_t);
// Returns the ID3D12Device* used by this surface's renderer. Shared texture
// consumers should call OpenSharedResource1 on this device to avoid
// cross-device synchronization issues. Returns NULL on non-DX12 builds or if
// the renderer device is not yet initialized. Device-removed recovery
// replaces the device, including when the surface is hidden: do not cache
// this pointer across a `version` change in ghostty_surface_shared_texture_s
// or across a recovery. This and the other surface device queries wait for
// the renderer's draw lock, so they can block for the length of a frame, or
// of a device rebuild after a TDR.
GHOSTTY_API void* ghostty_surface_get_d3d12_device(ghostty_surface_t);
// Returns the DirectComposition surface handle backing this surface's swap
// chain in SwapChainPanel mode. Bind it to a WinUI 3 SwapChainPanel via
// ISwapChainPanelNative2::SetSwapChainHandle. Returns NULL on non-DX12
// builds or when the surface is not in SwapChainPanel mode. Ghostty owns
// the handle for the surface lifetime -- do NOT CloseHandle it. The
// swap-chain object behind the handle is replaced on device recovery, so do
// not cache a raw swap-chain pointer.
GHOSTTY_API void* ghostty_surface_get_swap_chain_handle(ghostty_surface_t);

// Snapshot of the shared-texture state for a surface. All fields are
// filled in atomically by a single ghostty_surface_shared_texture()
// call so consumers never observe a torn read.
//
// Ownership: ghostty retains both NT HANDLEs in this struct for the
// surface lifetime -- do NOT CloseHandle either of them. The
// ID3D12Resource and ID3D12Fence returned by OpenSharedHandle on the
// consumer's device ARE owned by the consumer; Release() them when
// done, and re-open both handles whenever `version` changes.
typedef struct {
  // NT HANDLE from CreateSharedHandle on the underlying ID3D12Resource.
  // Consumers open via ID3D12Device::OpenSharedHandle on their own
  // device (cross-device) or on ghostty's device (same-device).
  void* resource_handle;

  // NT HANDLE from CreateSharedHandle on ghostty's ID3D12Fence. Does not
  // change on resize; it does change on device-removed recovery, which
  // also bumps `version`, so re-open it alongside the resource then.
  void* fence_handle;

  // Fence value ghostty will signal after completing the most recently
  // submitted frame. Consumers Wait for this value on their own
  // command queue before sampling the resource. Restarts from zero on
  // device-removed recovery, together with the new `fence_handle`.
  uint64_t fence_value;

  // Pixel dimensions of the shared resource. These match the size the
  // renderer most recently (re)created the resource at, and stay in
  // sync with `version` -- they change in the same atomic snapshot.
  uint32_t width;
  uint32_t height;

  // Monotonically increasing counter, incremented whenever the shared
  // resource is recreated (initial creation, resize, device-removed
  // recovery). Re-open the shared handle whenever this changes.
  uint64_t version;
} ghostty_surface_shared_texture_s;

// Fill `out` with the current shared-texture state for this surface.
// Returns true on success, false if the surface is not in shared
// texture mode (in which case `out` is left untouched). The read is
// atomic -- all fields correspond to the same renderer state snapshot.
// False is also what a surface returns while its device is being
// rebuilt after a TDR, so treat it as "poll again", not as a mode change.
GHOSTTY_API bool ghostty_surface_shared_texture(
    ghostty_surface_t,
    ghostty_surface_shared_texture_s* out);

// Diagnostics/testing hook: a snapshot of the frame the surface's
// renderer most recently presented. The texture is a COPY of the
// presented back buffer, never the presented buffer itself.
//
// Ownership: the CALLER owns both NT HANDLEs in this struct and must
// CloseHandle each of them when done. Closing both releases the
// underlying ID3D12Resource and ID3D12Fence.
typedef struct {
  // NT HANDLE to a B8G8R8A8_UNORM texture, surface-sized, in D3D12
  // resource state COMMON with D3D12_RESOURCE_FLAG_ALLOW_SIMULTANEOUS_
  // ACCESS. Open it with ID3D12Device::OpenSharedHandle on the
  // renderer's device (see ghostty_surface_get_d3d12_device) or with
  // ID3D11Device1::OpenSharedResource1 on any D3D11 device over the
  // same adapter, including a D3D11On12 wrapper.
  void* resource_handle;

  // NT HANDLE to a D3D12 fence signaled at `fence_value` once the GPU
  // has finished the copy into `resource_handle`. Wait for it before
  // reading the texture.
  void* fence_handle;

  // The value `fence_handle` is signaled with. Each snapshot carries a
  // fresh fence, so this is always 1.
  uint64_t fence_value;

  // Pixel dimensions of `resource_handle`.
  uint32_t width;
  uint32_t height;
} ghostty_surface_last_frame_texture_s;

// Fill `out` with a last-presented-frame snapshot. Returns true on
// success; returns false and leaves `out` untouched on non-DX12
// renderers, non-swap-chain modes, and allocation or submission
// failure. Submits GPU work: the call waits for the renderer's draw
// lock and can block for the length of a frame.
GHOSTTY_API bool ghostty_surface_get_last_frame_texture(
    ghostty_surface_t,
    ghostty_surface_last_frame_texture_s* out);

GHOSTTY_API ghostty_surface_size_s ghostty_surface_size(ghostty_surface_t);
// The config-derived pair the renderer is drawing, not an OSC override.
// Returns false when a dormant terminal could not be woken.
GHOSTTY_API bool ghostty_surface_background(ghostty_surface_t,
                                            ghostty_config_color_s*);
GHOSTTY_API bool ghostty_surface_foreground(ghostty_surface_t,
                                            ghostty_config_color_s*);
// Monotonic per-surface renderer config generation, bumped under the same
// lock as the pair.
GHOSTTY_API uint64_t ghostty_surface_config_generation(ghostty_surface_t);

typedef struct {
  ghostty_config_color_s background;
  ghostty_config_color_s foreground;
  uint64_t generation;
} ghostty_surface_colors_s;

// The pair and generation from one lock acquisition.
GHOSTTY_API bool ghostty_surface_colors(ghostty_surface_t,
                                        ghostty_surface_colors_s*);
GHOSTTY_API uint64_t ghostty_surface_foreground_pid(ghostty_surface_t);
GHOSTTY_API ghostty_string_s ghostty_surface_tty_name(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_set_color_scheme(ghostty_surface_t,
                                                     ghostty_color_scheme_e);
GHOSTTY_API ghostty_input_mods_e ghostty_surface_key_translation_mods(ghostty_surface_t,
                                                                         ghostty_input_mods_e);
GHOSTTY_API bool ghostty_surface_key(ghostty_surface_t, ghostty_input_key_s);
GHOSTTY_API bool ghostty_surface_key_is_binding(ghostty_surface_t,
                                                   ghostty_input_key_s,
                                                   ghostty_binding_flags_e* GHOSTTY_NULLABLE);
GHOSTTY_API void ghostty_surface_text(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API void ghostty_surface_paste_text(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API void ghostty_surface_preedit(ghostty_surface_t, const char* GHOSTTY_NULLABLE, uintptr_t);
GHOSTTY_API bool ghostty_surface_mouse_captured(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_mouse_button(ghostty_surface_t,
                                                 ghostty_input_mouse_state_e,
                                                 ghostty_input_mouse_button_e,
                                                 ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_pos(ghostty_surface_t,
                                              double,
                                              double,
                                              ghostty_input_mods_e);
GHOSTTY_API void ghostty_surface_mouse_scroll(ghostty_surface_t,
                                                 double,
                                                 double,
                                                 ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_surface_mouse_pressure(ghostty_surface_t, uint32_t, double);
GHOSTTY_API void ghostty_surface_ime_point(ghostty_surface_t, double*, double*, double*, double*);
GHOSTTY_API void ghostty_surface_request_close(ghostty_surface_t);
GHOSTTY_API void ghostty_surface_split(ghostty_surface_t, ghostty_action_split_direction_e);
GHOSTTY_API void ghostty_surface_split_focus(ghostty_surface_t,
                                                ghostty_action_goto_split_e);
GHOSTTY_API void ghostty_surface_split_resize(ghostty_surface_t,
                                                 ghostty_action_resize_split_direction_e,
                                                 uint16_t);
GHOSTTY_API void ghostty_surface_split_equalize(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_binding_action(ghostty_surface_t, const char*, uintptr_t);
GHOSTTY_API void ghostty_surface_complete_clipboard_request(
    ghostty_surface_t,
    const ghostty_clipboard_complete_s*,
    void*);
GHOSTTY_API void ghostty_surface_deny_clipboard_request(ghostty_surface_t,
                                                           void*);
GHOSTTY_API bool ghostty_surface_has_selection(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_read_selection(ghostty_surface_t, ghostty_text_s*);
GHOSTTY_API bool ghostty_surface_read_text(ghostty_surface_t,
                                              ghostty_selection_s,
                                              ghostty_text_s*);
GHOSTTY_API void ghostty_surface_free_text(ghostty_surface_t, ghostty_text_s*);

// One resolved cell of the viewport.
typedef struct {
  uint32_t codepoint; // primary codepoint, 0 = empty / wide spacer
  ghostty_config_color_s fg;
  ghostty_config_color_s bg;
} ghostty_cell_s;

// The viewport as row-major resolved cells. `cells` has `rows*cols` entries
// and is owned by libghostty; free it with ghostty_surface_free_cells.
typedef struct {
  ghostty_cell_s* cells;
  uint16_t rows;
  uint16_t cols;
  // Cursor in viewport coordinates, resolved under the same renderer-lock hold
  // as the cells. Valid only when cursor_in_viewport is true; false means the
  // cursor is below the viewport (it only ever scrolls up into scrollback).
  uint16_t cursor_row;
  uint16_t cursor_col;
  bool cursor_in_viewport;
} ghostty_cells_s;

GHOSTTY_API bool ghostty_surface_read_cells(ghostty_surface_t, ghostty_cells_s*);
GHOSTTY_API void ghostty_surface_free_cells(ghostty_surface_t, ghostty_cells_s*);

// The primary screen's row counts. `total_lines` is every row the primary page
// list represents and `screen_lines` is its viewport height, so
// `total_lines - screen_lines` is retained history. The alternate screen never
// retains scrollback; this reads the primary screen by key, not the active one.
typedef struct {
  uint64_t total_lines;
  uint64_t screen_lines;
} ghostty_history_s;

GHOSTTY_API bool ghostty_surface_read_history(ghostty_surface_t, ghostty_history_s*);

#ifdef __APPLE__
GHOSTTY_API void ghostty_surface_set_display_id(ghostty_surface_t, uint32_t);
GHOSTTY_API void* GHOSTTY_NULLABLE ghostty_surface_quicklook_font(ghostty_surface_t);
GHOSTTY_API bool ghostty_surface_quicklook_word(ghostty_surface_t, ghostty_text_s*);
#endif

GHOSTTY_API ghostty_inspector_t GHOSTTY_NULLABLE ghostty_surface_inspector(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_free(ghostty_surface_t);
GHOSTTY_API void ghostty_inspector_set_focus(ghostty_inspector_t, bool);
GHOSTTY_API void ghostty_inspector_set_content_scale(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_set_size(ghostty_inspector_t, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_mouse_button(ghostty_inspector_t,
                                                   ghostty_input_mouse_state_e,
                                                   ghostty_input_mouse_button_e,
                                                   ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_mouse_pos(ghostty_inspector_t, double, double);
GHOSTTY_API void ghostty_inspector_mouse_scroll(ghostty_inspector_t,
                                                   double,
                                                   double,
                                                   ghostty_input_scroll_mods_t);
GHOSTTY_API void ghostty_inspector_key(ghostty_inspector_t,
                                          ghostty_input_action_e,
                                          ghostty_input_key_e,
                                          ghostty_input_mods_e);
GHOSTTY_API void ghostty_inspector_text(ghostty_inspector_t, const char*);

#ifdef __APPLE__
GHOSTTY_API bool ghostty_inspector_metal_init(ghostty_inspector_t, void*);
GHOSTTY_API void ghostty_inspector_metal_render(ghostty_inspector_t, void*, void*);
GHOSTTY_API bool ghostty_inspector_metal_shutdown(ghostty_inspector_t);
#endif

#ifdef _WIN32
// device and command_queue are ID3D12Device*/ID3D12CommandQueue*; num_frames is
// the host's frames-in-flight count; rtv_format is the host swap chain's
// DXGI_FORMAT; command_list is an ID3D12GraphicsCommandList* with the render
// target already bound.
GHOSTTY_API bool ghostty_inspector_directx12_init(ghostty_inspector_t, void*, void*, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_directx12_render(ghostty_inspector_t, void*);
GHOSTTY_API void ghostty_inspector_directx12_shutdown(ghostty_inspector_t);

// Swap-chain-owning variant, where libghostty creates and drives the swap
// chain bound to the embedder's SwapChainPanel, rather than rendering into a
// command list the embedder owns.
//
// init takes an ISwapChainPanelNative* plus the panel size in pixels; resize
// takes the new pixel size. The panel pointer is borrowed for the duration of
// the init call only: the embedder may release it once init returns, so an
// implementation that retains the panel must AddRef it.
//
// Skip present/resize/shutdown when init returns false.
GHOSTTY_API bool ghostty_inspector_directx12_surface_init(ghostty_inspector_t, void*, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_directx12_surface_present(ghostty_inspector_t);
GHOSTTY_API void ghostty_inspector_directx12_surface_resize(ghostty_inspector_t, uint32_t, uint32_t);
GHOSTTY_API void ghostty_inspector_directx12_surface_shutdown(ghostty_inspector_t);
#endif

// APIs I'd like to get rid of eventually but are still needed for now.
// Don't use these unless you know what you're doing.
GHOSTTY_API void ghostty_set_window_background_blur(ghostty_app_t, void*);

// Benchmark API, if available.
GHOSTTY_API bool ghostty_benchmark_cli(const char*, const char*);

#if defined(__clang__)
  #pragma clang assume_nonnull end
#endif

// Log bridge. Lets an embedder receive every std.log message libghostty
// emits. scope_ptr/message_ptr are NOT null-terminated; use the
// companion length. user_data is echoed verbatim from the registration
// call. Invoked from whichever thread produces the log, so callbacks
// must be thread-safe. Level ordinals are pinned:
//   0 = debug, 1 = info, 2 = warn, 3 = err.
// Pass NULL cb to clear any previously-installed callback.
typedef void (*ghostty_log_callback)(
    uint32_t level,
    const char *scope_ptr,
    uintptr_t scope_len,
    const char *message_ptr,
    uintptr_t message_len,
    void *user_data);
GHOSTTY_API void ghostty_log_set_callback(ghostty_log_callback cb,
                                          void *user_data);

#ifdef __cplusplus
}
#endif

#endif /* GHOSTTY_H */
