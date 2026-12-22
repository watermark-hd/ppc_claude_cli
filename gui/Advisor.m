// Advisor.m — iBook G4 Advisor の設定・起動用GUI (Mac OS X 10.4 Tiger / PowerPC)
//
// ~/.claude-agent-env を読み書きする設定画面を出し、Start ボタンで
// Terminal を開いて ~/bin/advisor を起動する。Xcode.app / Interface Builder
// なしで gcc だけでビルドできるよう、画面はすべてコードで組み立てる。
// Tiger の gcc 4.0 は Objective-C 2.0 非対応なので、プロパティや
// 高速列挙は使わず、メモリ管理も手動(retain/release)で書く。

#import <Cocoa/Cocoa.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <sys/stat.h>

// gcc 4.0 の @"" は非ASCII文字を正しく扱えないため、日本語はUTF-8から作る
#define U(s) [NSString stringWithUTF8String:(s)]

// 10.4 のヘッダからは消えているが実装は残っている。nibなしで
// アプリケーションメニューを作るのに必要。
@interface NSApplication (AdvisorAppleMenu)
- (void)setAppleMenu:(NSMenu *)menu;
@end

// このアプリが管理する環境変数。これ以外の行は設定ファイルにそのまま残す。
static NSArray *managedKeys(void)
{
    return [NSArray arrayWithObjects:@"CLAUDE_PROVIDER", @"ANTHROPIC_API_KEY",
            @"GEMINI_API_KEY", @"OPENAI_BASE_URL", @"OPENAI_API_KEY", nil];
}

@interface AdvisorController : NSObject {
    NSWindow *window;
    NSPopUpButton *providerPopup;
    NSSecureTextField *anthropicField;
    NSSecureTextField *geminiField;
    NSTextField *openaiURLField;
    NSSecureTextField *openaiKeyField;
    NSTextField *statusLabel;
    NSMutableArray *otherLines;   // 管理外の行(保存時にそのまま書き戻す)
}
- (void)buildWindow;
- (void)loadSettings;
- (BOOL)saveSettings;
- (void)save:(id)sender;
- (void)start:(id)sender;
@end

@implementation AdvisorController

- (id)init
{
    if ((self = [super init])) {
        otherLines = [[NSMutableArray alloc] init];
    }
    return self;
}

- (void)dealloc
{
    [otherLines release];
    [window release];
    [super dealloc];
}

- (NSString *)envPath
{
    return [NSHomeDirectory() stringByAppendingPathComponent:@".claude-agent-env"];
}

- (NSString *)advisorPath
{
    return [NSHomeDirectory() stringByAppendingPathComponent:@"bin/advisor"];
}

// ---- 画面の組み立て ----

- (NSTextField *)labelAt:(NSRect)r text:(NSString *)text size:(float)size
{
    NSTextField *l = [[[NSTextField alloc] initWithFrame:r] autorelease];
    [l setStringValue:text];
    [l setEditable:NO];
    [l setSelectable:NO];
    [l setBezeled:NO];
    [l setDrawsBackground:NO];
    [l setFont:[NSFont systemFontOfSize:size]];
    [[window contentView] addSubview:l];
    return l;
}

- (void)addRowLabel:(NSString *)text y:(float)y
{
    NSTextField *l = [self labelAt:NSMakeRect(10, y + 2, 240, 18) text:text size:12];
    [l setAlignment:NSRightTextAlignment];
}

- (id)addField:(Class)cls y:(float)y placeholder:(NSString *)ph
{
    NSTextField *f = [[[cls alloc] initWithFrame:NSMakeRect(260, y, 290, 22)] autorelease];
    [[f cell] setScrollable:YES];
    if (ph) [[f cell] setPlaceholderString:ph];
    [[window contentView] addSubview:f];
    return f;
}

- (NSButton *)addButton:(NSString *)title frame:(NSRect)r action:(SEL)action
{
    NSButton *b = [[[NSButton alloc] initWithFrame:r] autorelease];
    [b setTitle:title];
    [b setBezelStyle:NSRoundedBezelStyle];
    [b setTarget:self];
    [b setAction:action];
    [[window contentView] addSubview:b];
    return b;
}

- (void)buildWindow
{
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 570, 345)
                                         styleMask:(NSTitledWindowMask | NSClosableWindowMask | NSMiniaturizableWindowMask)
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    [window setTitle:@"iBook G4 Advisor"];

    [self labelAt:NSMakeRect(20, 300, 530, 26) text:@"iBook G4 Advisor" size:18];
    [self labelAt:NSMakeRect(20, 280, 530, 18)
             text:U("設定して Start を押すと Terminal で始まります。 / Set up, then press Start.")
             size:11];

    [self addRowLabel:U("使うAI / AI to use:") y:240];
    providerPopup = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(257, 236, 296, 26) pullsDown:NO] autorelease];
    [providerPopup addItemWithTitle:@"Claude (Anthropic)"];
    [providerPopup addItemWithTitle:@"Gemini (Google)"];
    [providerPopup addItemWithTitle:U("OpenAI互換サーバー / OpenAI-compatible")];
    [[window contentView] addSubview:providerPopup];

    [self addRowLabel:U("Claude APIキー / API key:") y:200];
    anthropicField = [self addField:[NSSecureTextField class] y:200 placeholder:@"sk-ant-..."];

    [self addRowLabel:U("Gemini APIキー / API key:") y:166];
    geminiField = [self addField:[NSSecureTextField class] y:166 placeholder:@"AIza..."];

    [self addRowLabel:U("OpenAI互換URL / Server URL:") y:132];
    openaiURLField = [self addField:[NSTextField class] y:132 placeholder:@"http://192.168.1.50:8080/v1"];

    [self addRowLabel:U("OpenAI互換キー(任意) / Key (optional):") y:98];
    openaiKeyField = [self addField:[NSSecureTextField class] y:98 placeholder:nil];

    [self labelAt:NSMakeRect(20, 66, 530, 18)
             text:U("使わないAIの欄は空欄でかまいません。 / Leave unused fields blank.")
             size:10];

    statusLabel = [self labelAt:NSMakeRect(20, 20, 260, 18) text:@"" size:11];

    [self addButton:U("保存 / Save") frame:NSMakeRect(330, 12, 115, 32) action:@selector(save:)];
    NSButton *startButton = [self addButton:@"Start" frame:NSMakeRect(450, 12, 105, 32) action:@selector(start:)];
    [startButton setKeyEquivalent:@"\r"];   // Return キーで Start

    [window setAutorecalculatesKeyViewLoop:YES];  // Tab キーで欄を移動
    [window setInitialFirstResponder:anthropicField];
    [window center];
}

// ---- 設定ファイルの読み込み ----

// "export NAME=value" 形式の行から NAME と value を取り出す。該当しなければ NO。
static BOOL parseExportLine(NSString *line, NSString **name, NSString **value)
{
    NSString *s = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([s hasPrefix:@"export "]) s = [s substringFromIndex:7];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSRange eq = [s rangeOfString:@"="];
    if (eq.location == NSNotFound || eq.location == 0) return NO;
    NSString *n = [s substringToIndex:eq.location];
    NSString *v = [s substringFromIndex:eq.location + 1];
    // 手で書かれた設定に引用符が付いていたら外す
    if ([v length] >= 2) {
        unichar a = [v characterAtIndex:0], b = [v characterAtIndex:[v length] - 1];
        if ((a == '"' && b == '"') || (a == '\'' && b == '\''))
            v = [v substringWithRange:NSMakeRange(1, [v length] - 2)];
    }
    *name = n;
    *value = v;
    return YES;
}

- (void)loadSettings
{
    NSMutableDictionary *vals = [NSMutableDictionary dictionary];
    NSArray *keys = managedKeys();
    [otherLines removeAllObjects];

    NSString *text = [NSString stringWithContentsOfFile:[self envPath]
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (text) {
        NSArray *lines = [text componentsSeparatedByString:@"\n"];
        unsigned i;
        for (i = 0; i < [lines count]; i++) {
            NSString *line = [lines objectAtIndex:i];
            NSString *name = nil, *value = nil;
            if (parseExportLine(line, &name, &value) && [keys containsObject:name]) {
                [vals setObject:value forKey:name];   // 同じ名前が複数あれば後勝ち(bashと同じ)
            } else if ([[line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] length] > 0) {
                [otherLines addObject:line];
            }
        }
    }

    NSString *v;
    if ((v = [vals objectForKey:@"ANTHROPIC_API_KEY"])) [anthropicField setStringValue:v];
    if ((v = [vals objectForKey:@"GEMINI_API_KEY"]))    [geminiField setStringValue:v];
    if ((v = [vals objectForKey:@"OPENAI_BASE_URL"]))   [openaiURLField setStringValue:v];
    if ((v = [vals objectForKey:@"OPENAI_API_KEY"]))    [openaiKeyField setStringValue:v];

    // プロバイダ未指定時はエージェント本体と同じ決め方: Claudeのキーがあれば Claude、なければ Gemini
    NSString *p = [vals objectForKey:@"CLAUDE_PROVIDER"];
    if (!p) p = [vals objectForKey:@"ANTHROPIC_API_KEY"] ? @"anthropic" : @"gemini";
    if ([p isEqualToString:@"gemini"])      [providerPopup selectItemAtIndex:1];
    else if ([p isEqualToString:@"openai"]) [providerPopup selectItemAtIndex:2];
    else                                    [providerPopup selectItemAtIndex:0];

    if (!text)
        [statusLabel setStringValue:U("まだ設定がありません。 / No settings yet.")];
}

// ---- 設定ファイルへの保存 ----

- (void)alert:(NSString *)title message:(NSString *)msg
{
    NSRunAlertPanel(title, @"%@", @"OK", nil, nil, msg);
}

// 設定ファイルは bash が source するので、値に空白や記号が入っていると
// 壊れたり別のコマンドとして実行されたりする。キーやURLには不要な文字なので弾く。
static BOOL isSafeValue(NSString *v)
{
    NSMutableCharacterSet *bad = [[[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy] autorelease];
    [bad addCharactersInString:@"\"'`$\\;&|<>(){}*!#"];
    return [v rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static NSString *trimmed(NSTextField *f)
{
    return [[f stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (BOOL)saveSettings
{
    NSString *anthropic = trimmed(anthropicField);
    NSString *gemini    = trimmed(geminiField);
    NSString *url       = trimmed(openaiURLField);
    NSString *okey      = trimmed(openaiKeyField);
    int idx = [providerPopup indexOfSelectedItem];
    NSString *provider = idx == 1 ? @"gemini" : idx == 2 ? @"openai" : @"anthropic";

    // 選んだAIに必要な項目が入っているか
    if (idx == 0 && [anthropic length] == 0) {
        [self alert:U("Claude APIキーがありません / Claude API key missing")
            message:U("Claude を使うには Claude APIキーを入れてください。\nEnter a Claude API key to use Claude.")];
        return NO;
    }
    if (idx == 1 && [gemini length] == 0) {
        [self alert:U("Gemini APIキーがありません / Gemini API key missing")
            message:U("Gemini を使うには Gemini APIキーを入れてください。\nEnter a Gemini API key to use Gemini.")];
        return NO;
    }
    if (idx == 2 && [url length] == 0) {
        [self alert:U("URLがありません / Server URL missing")
            message:U("OpenAI互換サーバーを使うには URL を入れてください。\n例: http://192.168.1.50:8080/v1\nEnter the server URL, e.g. http://192.168.1.50:8080/v1")];
        return NO;
    }
    if ([url length] > 0 && !([url hasPrefix:@"http://"] || [url hasPrefix:@"https://"])) {
        [self alert:U("URLの形式が違います / Invalid URL")
            message:U("URL は http:// か https:// で始めてください。\nThe URL must start with http:// or https://.")];
        return NO;
    }
    NSArray *vals = [NSArray arrayWithObjects:anthropic, gemini, url, okey, nil];
    unsigned i;
    for (i = 0; i < [vals count]; i++) {
        if (!isSafeValue([vals objectAtIndex:i])) {
            [self alert:U("使えない文字があります / Invalid characters")
                message:U("キーやURLに空白・引用符・記号が入っています。コピーし直してください。\nA key or URL contains spaces, quotes or symbols. Please copy it again.")];
            return NO;
        }
    }

    // 管理外の行を先に、そのあと管理する項目を書く
    NSMutableString *out = [NSMutableString string];
    for (i = 0; i < [otherLines count]; i++)
        [out appendFormat:@"%@\n", [otherLines objectAtIndex:i]];
    [out appendFormat:@"export CLAUDE_PROVIDER=%@\n", provider];
    if ([anthropic length]) [out appendFormat:@"export ANTHROPIC_API_KEY=%@\n", anthropic];
    if ([gemini length])    [out appendFormat:@"export GEMINI_API_KEY=%@\n", gemini];
    if ([url length])       [out appendFormat:@"export OPENAI_BASE_URL=%@\n", url];
    if ([okey length])      [out appendFormat:@"export OPENAI_API_KEY=%@\n", okey];

    // 一時ファイルに 0600 で書いてから rename する。キーが他人に読める
    // 瞬間を作らないため、NSString の atomically: 書き込みは使わない。
    NSString *path = [self envPath];
    NSString *tmp = [path stringByAppendingString:@".tmp"];
    NSData *data = [out dataUsingEncoding:NSUTF8StringEncoding];
    int fd = open([tmp fileSystemRepresentation], O_WRONLY | O_CREAT | O_TRUNC, 0600);
    BOOL ok = (fd >= 0);
    if (ok) {
        fchmod(fd, 0600);   // 古い .tmp が残っていた場合も権限を揃える
        const char *bytes = [data bytes];
        size_t left = [data length];
        while (ok && left > 0) {
            ssize_t n = write(fd, bytes, left);
            if (n <= 0) ok = NO;
            else { bytes += n; left -= n; }
        }
        if (close(fd) != 0) ok = NO;
    }
    if (ok && rename([tmp fileSystemRepresentation], [path fileSystemRepresentation]) != 0) ok = NO;
    if (!ok) {
        unlink([tmp fileSystemRepresentation]);
        [self alert:U("保存できませんでした / Could not save")
            message:[NSString stringWithFormat:U("%@ に書き込めませんでした。\nCould not write %@."), path, path]];
        return NO;
    }
    [statusLabel setStringValue:U("保存しました。 / Saved.")];
    return YES;
}

- (void)save:(id)sender
{
    [self saveSettings];
}

// ---- Terminal で advisor を起動 ----

- (void)start:(id)sender
{
    if (![self saveSettings]) return;

    NSString *advisor = [self advisorPath];
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:advisor]) {
        [self alert:U("advisor が見つかりません / advisor not found")
            message:[NSString stringWithFormat:U("%@ がありません。先に Install.command を実行してください。\n%@ is missing. Please run Install.command first."), advisor, advisor]];
        return;
    }

    // フルパスで起動するので、~/.bash_profile の PATH 設定に左右されない。
    // exec は付けない: advisor を exit したあと、そのウィンドウで普通の
    // シェルに戻れるようにするため。
    //
    // Terminal が起動していなかった場合、起動時に空のウィンドウが1枚開く。
    // そこへ do script すると2枚目が開いてしまうので、その空ウィンドウで実行する。
    // (Tiger の AppleScript には "running" プロパティがないので、起動済みかは
    //  NSWorkspace で調べる)
    BOOL terminalRunning = NO;
    NSArray *apps = [[NSWorkspace sharedWorkspace] launchedApplications];
    unsigned i;
    for (i = 0; i < [apps count]; i++) {
        NSString *bid = [[apps objectAtIndex:i] objectForKey:@"NSApplicationBundleIdentifier"];
        if ([bid isEqualToString:@"com.apple.Terminal"]) { terminalRunning = YES; break; }
    }
    NSString *cmd = [NSString stringWithFormat:@"'%@'", advisor];
    NSString *src;
    if (terminalRunning) {
        src = [NSString stringWithFormat:
            @"tell application \"Terminal\"\n"
             "  activate\n"
             "  do script \"%@\"\n"
             "end tell\n", cmd];
    } else {
        src = [NSString stringWithFormat:
            @"tell application \"Terminal\"\n"
             "  activate\n"
             "  if (count of windows) > 0 then\n"
             "    do script \"%@\" in window 1\n"
             "  else\n"
             "    do script \"%@\"\n"
             "  end if\n"
             "end tell\n", cmd, cmd];
    }
    NSAppleScript *script = [[[NSAppleScript alloc] initWithSource:src] autorelease];
    NSDictionary *err = nil;
    if (![script executeAndReturnError:&err]) {
        [self alert:U("Terminal を開けませんでした / Could not open Terminal")
            message:[NSString stringWithFormat:@"%@", [err objectForKey:NSAppleScriptErrorMessage]]];
        return;
    }
    [NSApp terminate:nil];
}

// ---- アプリケーションのデリゲート ----

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    [self buildWindow];
    [self loadSettings];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
    return YES;
}

@end

// nib を使わないので、メニューもコードで作る。編集メニューがないと
// テキスト欄で Cmd-V(ペースト)が効かず、キーを貼り付けられない。
static void buildMenus(void)
{
    NSMenu *mainMenu = [[[NSMenu alloc] initWithTitle:@"MainMenu"] autorelease];

    NSMenuItem *appItem = [mainMenu addItemWithTitle:@"Advisor" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[[NSMenu alloc] initWithTitle:@"Advisor"] autorelease];
    [appMenu addItemWithTitle:U("Advisor を終了 / Quit Advisor") action:@selector(terminate:) keyEquivalent:@"q"];
    [mainMenu setSubmenu:appMenu forItem:appItem];
    [NSApp setAppleMenu:appMenu];

    NSMenuItem *editItem = [mainMenu addItemWithTitle:U("編集") action:NULL keyEquivalent:@""];
    NSMenu *editMenu = [[[NSMenu alloc] initWithTitle:U("編集")] autorelease];
    [editMenu addItemWithTitle:U("カット / Cut") action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:U("コピー / Copy") action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:U("ペースト / Paste") action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:U("すべてを選択 / Select All") action:@selector(selectAll:) keyEquivalent:@"a"];
    [mainMenu setSubmenu:editMenu forItem:editItem];

    [NSApp setMainMenu:mainMenu];
}

int main(int argc, char *argv[])
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [NSApplication sharedApplication];
    buildMenus();
    AdvisorController *controller = [[AdvisorController alloc] init];
    [NSApp setDelegate:controller];
    [NSApp run];
    [controller release];
    [pool release];
    return 0;
}
