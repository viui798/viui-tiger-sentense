#import <Cocoa/Cocoa.h>
#include <rime_api.h>
#include <unistd.h>

static RimeApi *api;
static RimeSessionId sid;

@interface TigerEditor : NSTextView
@property NSTextField *menuLine;
@property NSString *first;
@property BOOL nativeRoute;
@end

@implementation TigerEditor
- (void)keyDown:(NSEvent *)event {
  NSString *chars = event.characters;
  if (chars.length != 1 || (event.modifierFlags &
      (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption))) {
    [super keyDown:event];
    return;
  }
  int key = [chars characterAtIndex:0];
  switch (key) {
    case 127: case 8: key = 0xff08; break;
    case 13: key = 0xff0d; break;
    case 27: key = 0xff1b; break;
    case 9: key = 0xff09; break;
  }
  if (key >= 0xf700 && key < 0xf900) {
    [super keyDown:event];
    return;
  }
  bool handled = api->process_key(sid, key, 0);
  RIME_STRUCT(RimeCommit, commit);
  if (api->get_commit(sid, &commit)) {
    [self insertText:@(commit.text) replacementRange:self.selectedRange];
    api->free_commit(&commit);
  }
  char raw[4096] = {};
  api->get_property(sid, "_tiger_native_raw", raw, sizeof(raw));
  self.nativeRoute = raw[0] != 0;
  self.first = @"";
  NSMutableString *line = [NSMutableString stringWithString:self.nativeRoute ? @"C++    " : @"Lua    "];
  RIME_STRUCT(RimeContext, ctx);
  if (api->get_context(sid, &ctx)) {
    if (ctx.composition.preedit)
      [line appendFormat:@"%s    ", ctx.composition.preedit];
    for (int i = 0; i < ctx.menu.num_candidates; ++i) {
      if (!i) self.first = @(ctx.menu.candidates[i].text);
      [line appendFormat:@"%d. %@   ", i+1, @(ctx.menu.candidates[i].text)];
    }
    if (!ctx.composition.length && !ctx.menu.num_candidates) {
      self.nativeRoute = NO;
      [line setString:@"输入 zhhmn 后按空格，或用反引号引导拼音反查"];
    }
    api->free_context(&ctx);
  }
  self.menuLine.stringValue = line;
  if (!handled) [super keyDown:event];
}
@end

static bool replay(TigerEditor *editor, NSString *keys, NSString *first, bool native) {
  for (NSUInteger i=0; i<keys.length; ++i) {
    NSString *ch = [keys substringWithRange:NSMakeRange(i,1)];
    NSEvent *event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:editor.window.windowNumber context:nil
        characters:ch charactersIgnoringModifiers:ch isARepeat:NO keyCode:0];
    [editor.window sendEvent:event];
  }
  NSLog(@"%@ / %@", editor.menuLine.stringValue, editor.string);
  return [editor.first isEqual:first] && editor.nativeRoute == native;
}

int main(int argc, char **argv) {
 @autoreleasepool {
  [NSApplication sharedApplication];
  BOOL test = argc == 3 && !strcmp(argv[1], "--test");
  NSString *base = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;
  if ([base hasSuffix:@".disabled"]) return 5;
  NSString *profile = test ? @(argv[2]) : [base stringByAppendingPathComponent:@"profile"];
  NSString *shared = @"/Library/Input Methods/Squirrel.app/Contents/SharedSupport";
  if (chdir(profile.fileSystemRepresentation)) return 2;
  api = rime_get_api();
  RIME_STRUCT(RimeTraits, traits);
  traits.user_data_dir = profile.fileSystemRepresentation;
  traits.log_dir = traits.user_data_dir;
  traits.shared_data_dir = shared.fileSystemRepresentation;
  traits.app_name = "rime.tiger.desktop";
  traits.min_log_level = 3;
  api->setup(&traits);
  api->initialize(&traits);
  sid = api->create_session();
  if (!sid || !api->select_schema(sid, "tiger_sentence")) return 3;
  api->set_option(sid, "ascii_mode", False);
  api->set_option(sid, "yin", True);
  api->set_option(sid, "yin_qp", True);
  NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,780,350)
    styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
  win.releasedWhenClosed = NO;
  win.title = @"芝士虎整 · 原生引擎试打";
  TigerEditor *editor = [[TigerEditor alloc] initWithFrame:NSMakeRect(16,16,748,265)];
  editor.font = [NSFont systemFontOfSize:22];
  editor.richText = NO;
  editor.menuLine = [NSTextField labelWithString:@"输入 zhhmn 后按空格，或用反引号引导拼音反查"];
  editor.menuLine.frame = NSMakeRect(16,290,748,48);
  editor.menuLine.font = [NSFont systemFontOfSize:17];
  [win.contentView addSubview:editor.menuLine];
  [win.contentView addSubview:editor];
  [win makeFirstResponder:editor];
  int result = 0;
  if (test) {
    bool ok = replay(editor, @"zhhmn", @"虎码", true)
      && replay(editor, @"\177mn", @"虎码", true)
      && replay(editor, @" ", @"", false) && [editor.string isEqual:@"虎码"]
      && replay(editor, @"`nihao", @"你好", false)
      && replay(editor, @" ", @"", false) && [editor.string isEqual:@"虎码你好"];
    api->set_option(sid, "tiger_native", False);
    if (!ok || !replay(editor, @"zhhmn", @"虎码", false)) result = 4;
  } else {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification
      object:win queue:nil usingBlock:^(NSNotification *) { [NSApp stop:nil]; }];
    [win center];
    [win makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [NSApp run];
  }
  api->destroy_session(sid);
  api->finalize();
  return result;
 }
}
