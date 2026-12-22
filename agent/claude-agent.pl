#!/usr/bin/perl
# claude-agent.pl — iBook G4 (Mac OS X 10.4 Tiger, Perl 5.8.6) 向けの
# 自己完結型 Claude APIエージェント。外部CPANモジュールに依存しない。
#
# 前提: ~/claude-build/build/remote-build-*.sh でビルドした
#       /usr/local/claude-toolchain/bin/curl (TLS1.2/1.3対応) が使えること。
#
# 使い方:
#   export ANTHROPIC_API_KEY=sk-ant-...
#   perl claude-agent.pl

use strict;
use warnings;
use utf8;  # このファイル自身に書かれた日本語リテラルをUTF-8として解釈する
use Encode qw(decode encode FB_DEFAULT);

# 画面出力は明示的にUTF-8として扱う。
binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

# STDINはあえて生バイトのまま(:encoding層を付けない)にしておく。
# Perl 5.8.6のPerlIO :encoding(UTF-8) は、実際のキーボード入力のように
# バイトが少しずつ届く対話的な読み込みだと、マルチバイト文字の途中で
# 読み込みバッファが分割されてしまい "utf8 does not map to Unicode" と
# いう文字化けエラーを起こすことがある(パイプ経由の一括入力では再現
# しない)。そのため、行を読み終えてバイト列が全部揃った後にまとめて
# デコードする(下のwhileループ内)方式にしている。

# :encoding層を付けるとSTDOUTの自動フラッシュが効かなくなり、プロンプトの
# 表示がAPI応答まで遅延して見えることがあるため、明示的に毎回flushする。
$| = 1;

# ------------------------------------------------------------------
# 設定
# ------------------------------------------------------------------
my $CURL      = $ENV{CLAUDE_CURL} || '/usr/local/claude-toolchain/bin/curl';
my $CACERT    = $ENV{CLAUDE_CACERT} || '/usr/local/claude-toolchain/cacert.pem';
my $MAX_TOKENS = 4096;
# setup.shが使うのと同じパス。/claude, /gemini で新しく入力したキーを
# 保存する時に使う(setup.shを介さない場合の書き込み先)。
my $ENV_FILE_PATH = ($ENV{HOME} || '.') . '/.claude-agent-env';

# プロバイダ切り替え。CLAUDE_PROVIDER=gemini でクレジットカード登録不要の
# Gemini API無料枠を使う(デフォルトはこれまで通りAnthropic)。会話中に
# /claude, /gemini でも切り替えられる(下の configure_provider 参照)。
my ($PROVIDER, $API_KEY, $MODEL, $API_URL, $ANTHROPIC_VERSION);

# $providerに応じて$API_KEY/$MODEL/$API_URL等を(再)設定する。起動時と、
# 会話中の /claude, /gemini コマンドの両方から呼ばれる。対応する環境変数
# (ANTHROPIC_API_KEY / GEMINI_API_KEY) が無い場合はdieする — 起動時は
# それでプログラムごと終了、実行中の切り替え時は呼び出し側でevalして
# catchし、今のプロバイダのまま継続する。
sub configure_provider {
    my ($provider) = @_;
    if ($provider eq 'gemini') {
        $ENV{GEMINI_API_KEY} or die "GEMINI_API_KEY is not set. / GEMINI_API_KEY を設定してください\n";
        $API_KEY = $ENV{GEMINI_API_KEY};
        $MODEL   = $ENV{CLAUDE_MODEL} || 'gemini-3.5-flash-lite';
        $API_URL = "https://generativelanguage.googleapis.com/v1beta/models/$MODEL:generateContent";
    }
    elsif ($provider eq 'anthropic') {
        $ENV{ANTHROPIC_API_KEY} or die "ANTHROPIC_API_KEY is not set. / ANTHROPIC_API_KEY を設定してください\n";
        $API_KEY = $ENV{ANTHROPIC_API_KEY};
        $MODEL   = $ENV{CLAUDE_MODEL} || 'claude-sonnet-4-5-20250929';
        $API_URL = 'https://api.anthropic.com/v1/messages';
        $ANTHROPIC_VERSION = '2023-06-01';
    }
    elsif ($provider eq 'openai') {
        # OpenAI互換のchat/completionsエンドポイントなら何でも。想定は
        # LAN内の速いマシンで動かすローカルLLM(llama.cpp / Ollama /
        # LM Studio など)。$OPENAI_BASE_URL は "http://host:port/v1" の形。
        my $base = $ENV{OPENAI_BASE_URL}
            or die "OPENAI_BASE_URL is not set (e.g. http://192.168.1.50:8080/v1).\n"
                 . "OPENAI_BASE_URL を設定してください(例: http://192.168.1.50:8080/v1)\n";
        $base =~ s{/+$}{};
        $API_KEY = $ENV{OPENAI_API_KEY} || 'not-needed';  # 不要なサーバーが多い
        $MODEL   = $ENV{CLAUDE_MODEL} || 'local-model';
        $API_URL = "$base/chat/completions";
    }
    else {
        die "Unknown provider '$provider' (use anthropic / gemini / openai).\n"
          . "不明なプロバイダ: '$provider'(anthropic / gemini / openai を指定してください)\n";
    }
    $PROVIDER = $provider;
}

# プロバイダ決定: 明示指定が無ければ、Anthropicのキーがあればそちら、
# 無ければ Gemini(無料枠。新規ユーザーはこちらに誘導する)。
my $_want_provider = $ENV{CLAUDE_PROVIDER};
if (!defined $_want_provider || $_want_provider eq '') {
    $_want_provider = $ENV{ANTHROPIC_API_KEY} ? 'anthropic' : 'gemini';
}
unless (eval { configure_provider($_want_provider); 1 }) {
    my $err = $@ || "Configuration error / 設定エラー\n";
    # Geminiのキーが無いまま起動された時だけ、取得を手順付きで案内する。
    # それ以外(Anthropicキー未設定、不明なプロバイダ等)は従来通りdie。
    if ($_want_provider eq 'gemini' && !$ENV{GEMINI_API_KEY}) {
        my $key = gemini_key_setup();
        unless (defined $key && $key ne '') {
            print "\nNo API key was set, so exiting. / APIキーが設定されなかったため終了します。\n";
            exit 1;
        }
        $ENV{GEMINI_API_KEY} = $key;
        configure_provider('gemini');
    }
    else {
        die $err;
    }
}

my $SYSTEM_PROMPT = <<'EOS';
You are a lightweight coding assistant running in the terminal of an
old Mac (the exact machine is given at the end of this prompt). You have
four tools available: read_file, write_file, list_dir, and run_shell.
Use them to read/write files and run commands in the user's working
directory. Keep replies concise, and always reply in the same language
the user wrote in (if they write in Japanese, reply in Japanese; if
English, reply in English; and so on for other languages). Write only
your final reply: do not write out your analysis of the request, your
thought process, or draft replies.

Environment quirks to keep in mind for run_shell, so you get it right on
the first try instead of trial-and-error (each attempt needs the user's
explicit y/N confirmation, so retries are especially disruptive here):
- The system's stock `curl` is linked against an old OpenSSL and cannot
  make HTTPS requests (TLS handshake failure). A modern, TLS-capable curl
  is available via the `$CLAUDE_CURL` environment variable instead - for
  any HTTPS fetch, use `"$CLAUDE_CURL" --cacert "$CLAUDE_CACERT" ...`
  rather than plain `curl`.
- If Python is needed, assume it's an old Python 2.x (no `urllib.request`,
  no f-strings, no `except X as e:` - use `except Exception, e:` and the
  legacy `urllib`/`urllib2` modules instead).
EOS

# 実際に動いているMacの機種とOS(システムプロンプト用)。起動時に1回だけ調べる。
# 以前はシステムプロンプトに「iBook G4」と決め打ちで書いていたため、
# PowerBook G4などで動かしても「iBook G4をお使いですね」と言われていた。
# 機種名は system_profiler の "Machine Name"(Tiger)/"Model Name"(Leopard以降)
# から取り、取れなければ hw.model(例: PowerBook6,5)で代用する。
sub _detect_machine {
    my $hw = `system_profiler SPHardwareDataType 2>/dev/null`;
    my ($name) = $hw =~ /^\s*(?:Machine Name|Model Name):\s*(.+?)\s*$/m;
    my $model = `sysctl -n hw.model 2>/dev/null`;
    $model =~ s/\s+\z//;
    my $arch = `uname -p 2>/dev/null`;
    $arch =~ s/\s+\z//;
    my $ver = `sw_vers -productVersion 2>/dev/null`;
    $ver =~ s/\s+\z//;

    my $desc = $arch eq 'powerpc' ? 'a PowerPC Mac' : 'a Mac';
    if (defined $name && $name ne '') {
        $desc .= ", $name";
        $desc .= " ($model)" if $model ne '';
    }
    elsif ($model ne '') {
        $desc .= " (model identifier $model)";
    }
    if ($ver ne '') {
        my %codename = ('10.2' => 'Jaguar', '10.3' => 'Panther', '10.4' => 'Tiger',
                        '10.5' => 'Leopard', '10.6' => 'Snow Leopard');
        my ($major) = $ver =~ /^(\d+\.\d+)/;
        $desc .= ", running Mac OS X $ver";
        $desc .= " $codename{$major}" if defined $major && $codename{$major};
    }
    return $desc;
}
my $MACHINE_DESC = _detect_machine();

# 今どのAIと話しているかをシステムプロンプトに書き足す。書かないと
# Gemini などが自分を Claude だと名乗ることがある(会話中に /claude /gemini
# で切り替えられるので、送信のたびに今の $PROVIDER / $MODEL から作る)。
sub system_prompt_for_current_provider {
    my $who;
    if ($PROVIDER eq 'gemini') {
        $who = "You are Google's Gemini model ($MODEL), accessed through the Gemini API.";
    }
    elsif ($PROVIDER eq 'anthropic') {
        $who = "You are Anthropic's Claude model ($MODEL), accessed through the Anthropic API.";
    }
    else {
        $who = "You are a language model served by an OpenAI-compatible server "
             . "(usually a local LLM on the user's network); the configured model name is "
             . "\"$MODEL\". If you are not sure which model you are, say so rather than guessing.";
    }
    return $SYSTEM_PROMPT
         . "\nMachine: you are running on $MACHINE_DESC.\n"
         . "\nIdentity: $who If the user asks which AI or model you are, answer "
         . "accordingly and never claim to be a different model. Earlier turns in this "
         . "conversation may have come from a different AI, because the user can switch "
         . "AIs mid-conversation.\n";
}

# 返答の前に付ける名前(例: "gemini> ")。どのAIが答えたか一目で分かるように。
sub reply_label {
    return $PROVIDER eq 'anthropic' ? 'claude'
         : $PROVIDER eq 'gemini'    ? 'gemini'
         :                            'local';
}

# ------------------------------------------------------------------
# 最小限のJSONエンコーダ/デコーダ (依存ゼロ、Claude APIのメッセージ
# 構造に必要な範囲をカバーする再帰下降パーサー)
# ------------------------------------------------------------------
package MiniJSON;

sub encode {
    my ($v) = @_;
    my $r = ref $v;
    if ($r eq 'HASH') {
        return '{' . join(',', map {
            encode_string($_) . ':' . encode($v->{$_})
        } sort keys %$v) . '}';
    } elsif ($r eq 'ARRAY') {
        return '[' . join(',', map { encode($_) } @$v) . ']';
    } elsif (!defined $v) {
        return 'null';
    } elsif ($r eq 'SCALAR') {
        return $$v ? 'true' : 'false';
    } elsif ($v =~ /^-?\d+(\.\d+)?([eE][+-]?\d+)?$/) {
        return $v;
    } else {
        return encode_string($v);
    }
}

sub encode_string {
    my ($s) = @_;
    $s =~ s/([\\"])/\\$1/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\r/\\r/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/([\x00-\x1f])/sprintf('\\u%04x', ord($1))/ge;
    return '"' . $s . '"';
}

# decode: 文字列 -> Perlデータ構造。posを進めながら解析する。
sub decode {
    my ($text) = @_;
    my $pos = 0;
    my $val = _decode_value(\$text, \$pos);
    return $val;
}

sub _skip_ws {
    my ($t, $p) = @_;
    $$p++ while $$p < length($$t) && substr($$t, $$p, 1) =~ /[\s]/;
}

sub _decode_value {
    my ($t, $p) = @_;
    _skip_ws($t, $p);
    my $c = substr($$t, $$p, 1);
    if ($c eq '{') { return _decode_object($t, $p); }
    if ($c eq '[') { return _decode_array($t, $p); }
    if ($c eq '"') { return _decode_string($t, $p); }
    if (substr($$t, $$p, 4) eq 'true') { $$p += 4; return 1; }
    if (substr($$t, $$p, 5) eq 'false') { $$p += 5; return 0; }
    if (substr($$t, $$p, 4) eq 'null') { $$p += 4; return undef; }
    # number
    if (substr($$t, $$p) =~ /^(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)/) {
        $$p += length($1);
        return $1 + 0;
    }
    die "JSON parse error at pos $$p: " . substr($$t, $$p, 30) . "\n";
}

sub _decode_object {
    my ($t, $p) = @_;
    my %h;
    $$p++; # {
    _skip_ws($t, $p);
    if (substr($$t, $$p, 1) eq '}') { $$p++; return \%h; }
    while (1) {
        _skip_ws($t, $p);
        my $key = _decode_string($t, $p);
        _skip_ws($t, $p);
        $$p++; # :
        my $val = _decode_value($t, $p);
        $h{$key} = $val;
        _skip_ws($t, $p);
        my $c = substr($$t, $$p, 1);
        if ($c eq ',') { $$p++; next; }
        if ($c eq '}') { $$p++; last; }
        die "JSON parse error in object at pos $$p\n";
    }
    return \%h;
}

sub _decode_array {
    my ($t, $p) = @_;
    my @a;
    $$p++; # [
    _skip_ws($t, $p);
    if (substr($$t, $$p, 1) eq ']') { $$p++; return \@a; }
    while (1) {
        my $val = _decode_value($t, $p);
        push @a, $val;
        _skip_ws($t, $p);
        my $c = substr($$t, $$p, 1);
        if ($c eq ',') { $$p++; next; }
        if ($c eq ']') { $$p++; last; }
        die "JSON parse error in array at pos $$p\n";
    }
    return \@a;
}

sub _decode_string {
    my ($t, $p) = @_;
    $$p++; # opening "
    my $out = '';
    while (1) {
        my $c = substr($$t, $$p, 1);
        die "unterminated string\n" if $c eq '';
        if ($c eq '"') { $$p++; last; }
        if ($c eq '\\') {
            $$p++;
            my $e = substr($$t, $$p, 1);
            if ($e eq 'n') { $out .= "\n"; }
            elsif ($e eq 't') { $out .= "\t"; }
            elsif ($e eq 'r') { $out .= "\r"; }
            elsif ($e eq 'b') { $out .= "\b"; }
            elsif ($e eq 'f') { $out .= "\f"; }
            elsif ($e eq 'u') {
                my $hex = substr($$t, $$p + 1, 4);
                $out .= chr(hex($hex));
                $$p += 4;
            } else { $out .= $e; }
            $$p++;
        } else {
            $out .= $c;
            $$p++;
        }
    }
    return $out;
}

package main;

# ------------------------------------------------------------------
# curl 呼び出し (新しくビルドしたTLS1.2対応curlを使用)
# ------------------------------------------------------------------
sub call_api {
    # $headers はヘッダー文字列(例 "x-api-key: ...")の配列参照。
    # URL/ヘッダーをプロバイダごとに外から渡す薄いトランスポート層で、
    # このsub自体はAnthropicかGeminiかを一切知らない。
    my ($url, $headers, $body_json) = @_;

    my $tmp_req    = "/tmp/claude-agent-req-$$.json";
    my $tmp_resp   = "/tmp/claude-agent-resp-$$.json";
    my $tmp_config = "/tmp/claude-agent-curlcfg-$$.txt";

    open(my $fh, '>:encoding(UTF-8)', $tmp_req) or die "cannot write $tmp_req: $!\n";
    print $fh $body_json;
    close $fh;

    # APIキーを ps 出力に晒さないよう、コマンドライン引数ではなく
    # curlの設定ファイル(-K)経由でヘッダを渡す
    open(my $cf, '>', $tmp_config) or die "cannot write $tmp_config: $!\n";
    chmod 0600, $tmp_config;
    print $cf qq(url = "$url"\n);
    print $cf qq(request = "POST"\n);
    # cacert は TLS の時だけ必要。LAN内のローカルLLMは http:// のことが
    # 多く、その場合 cacert ファイルが無くても問題ないので送らない。
    print $cf qq(cacert = "$CACERT"\n) if $url =~ m{^https://}i;
    for my $h (@$headers) {
        print $cf qq(header = "$h"\n);
    }
    print $cf qq(data-binary = "\@$tmp_req"\n);
    print $cf qq(output = "$tmp_resp"\n);
    print $cf qq(write-out = "%{http_code}"\n);
    print $cf qq(silent\n);
    print $cf qq(show-error\n);
    close $cf;

    my $http_code = `@{[quote($CURL)]} -K @{[quote($tmp_config)]}`;
    unlink $tmp_req, $tmp_config;

    # STDIN読み込みと同じ理由(冒頭のコメント参照)で、ここも:encoding(UTF-8)
    # 層は使わない。Perl 5.8.6のPerlIO :encoding(UTF-8) は、レスポンスの
    # 中に日本語ファイル名などマルチバイト文字が含まれていると、読み込み
    # バッファの境目でその文字が分割されて "utf8 does not map to Unicode"
    # という警告と文字化けを起こすことがある。生バイトで丸ごと読んでから、
    # 最後にまとめてデコードすることでこれを避ける。
    open(my $rf, '<', $tmp_resp) or die "cannot read response: $!\n";
    local $/;
    my $resp_body_bytes = <$rf>;
    close $rf;
    unlink $tmp_resp;
    my $resp_body = decode('UTF-8', $resp_body_bytes, FB_DEFAULT);

    if ($http_code !~ /^2/) {
        die "API error (HTTP $http_code): $resp_body\n";
    }

    return MiniJSON::decode($resp_body);
}

sub quote {
    my ($s) = @_;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

# ------------------------------------------------------------------
# プロバイダごとのリクエスト構築・レスポンス解析
#
# 会話履歴(@messages)は常にAnthropicのcontent blocks形式
# (role => user/assistant, content => 文字列 or [{type=>text/tool_use/
# tool_result, ...}, ...]) を内部形式として保持する。Gemini利用時は
# APIを呼ぶ直前にだけこの内部形式をGeminiのcontents/parts形式に変換し、
# 応答が返ってきたらすぐ内部形式に変換し直す。そうすることで、会話ループや
# run_tool などの他のコードは一切プロバイダを意識しなくてよい。
# ------------------------------------------------------------------

sub build_headers {
    if ($PROVIDER eq 'gemini') {
        return [ "x-goog-api-key: $API_KEY", "content-type: application/json" ];
    }
    if ($PROVIDER eq 'openai') {
        return [ "authorization: Bearer $API_KEY", "content-type: application/json" ];
    }
    return [
        "x-api-key: $API_KEY",
        "anthropic-version: $ANTHROPIC_VERSION",
        "content-type: application/json",
    ];
}

sub build_request {
    my ($messages, $tools, $system) = @_;
    return build_request_gemini($messages, $tools, $system)   if $PROVIDER eq 'gemini';
    return build_request_openai($messages, $tools, $system)   if $PROVIDER eq 'openai';
    return build_request_anthropic($messages, $tools, $system);
}

sub build_request_anthropic {
    my ($messages, $tools, $system) = @_;
    return {
        model      => $MODEL,
        max_tokens => $MAX_TOKENS,
        system     => $system,
        messages   => $messages,
        tools      => $tools,
    };
}

sub build_request_gemini {
    my ($messages, $tools, $system) = @_;

    my @contents;
    for my $msg (@$messages) {
        my $role = $msg->{role} eq 'assistant' ? 'model' : 'user';
        my @parts;
        if (!ref $msg->{content}) {
            # ユーザーが直接打った、ブロック分割されていない生のテキスト
            push @parts, { text => $msg->{content} };
        }
        else {
            for my $block (@{ $msg->{content} }) {
                if ($block->{type} eq 'text') {
                    my $part = { text => $block->{text} };
                    $part->{thoughtSignature} = $block->{thought_signature} if defined $block->{thought_signature};
                    push @parts, $part;
                }
                elsif ($block->{type} eq 'tool_use') {
                    my $part = { functionCall => { name => $block->{name}, args => $block->{input} } };
                    # Gemini 3系は、functionCallを送り返す時に受け取った時と同じ
                    # thoughtSignatureを付け直さないと400エラーになる(Gemini 2.5
                    # までは無くても動いていたが、3系では必須の検証に変わった)。
                    $part->{thoughtSignature} = $block->{thought_signature} if defined $block->{thought_signature};
                    push @parts, $part;
                }
                elsif ($block->{type} eq 'tool_result') {
                    # Geminiはtool_use_idではなく名前でツール結果を紐付ける
                    push @parts, {
                        functionResponse => {
                            name     => $block->{name},
                            response => { output => $block->{content} },
                        },
                    };
                }
            }
        }
        push @contents, { role => $role, parts => \@parts };
    }

    my @function_declarations = map {
        +{ name => $_->{name}, description => $_->{description}, parameters => $_->{input_schema} }
    } @$tools;

    return {
        contents          => \@contents,
        systemInstruction => { parts => [ { text => $system } ] },
        tools             => [ { functionDeclarations => \@function_declarations } ],
        generationConfig  => {
            maxOutputTokens => $MAX_TOKENS,
            thinkingConfig  => _gemini_thinking_config(),
        },
    };
}

# Gemini 3系は thinkingLevel を省略すると既定で"HIGH"(できる限り深く考える)
# になり、「ビールの主成分は?」のような単純な質問でも最初の1文字が出るまで
# 数十秒かかることがある(実機で確認済み)。この非力なiBook上での対話用途では
# 速さを優先してLOWを既定にし、CLAUDE_GEMINI_THINKING=high で元の挙動に戻せる
# ようにする。Gemini 2.5系はthinkingLevelではなくthinkingBudget(0〜24576、
# -1で動的思考)を使うため、モデル名で分岐する。
sub _gemini_thinking_config {
    my $want_high = lc($ENV{CLAUDE_GEMINI_THINKING} || 'low') eq 'high';
    if ($MODEL =~ /^gemini-3/) {
        return { thinkingLevel => $want_high ? 'HIGH' : 'LOW' };
    }
    return { thinkingBudget => $want_high ? -1 : 0 };
}

# OpenAI互換(chat/completions)。内部形式(Anthropicのcontent blocks)を
# OpenAIのmessages配列へ変換する。system は独立フィールドではなく先頭の
# role=system メッセージ。assistantのtool_useは tool_calls[].function に、
# argumentsは「JSON文字列」で入れる(OpenAIの仕様)。tool_resultは
# role=tool の独立メッセージ(tool_call_idで紐付け)。
sub build_request_openai {
    my ($messages, $tools, $system) = @_;

    my @out = ({ role => 'system', content => $system });
    for my $msg (@$messages) {
        if (!ref $msg->{content}) {
            push @out, { role => $msg->{role}, content => $msg->{content} };
            next;
        }
        if ($msg->{role} eq 'assistant') {
            my $text = '';
            my @tool_calls;
            for my $block (@{ $msg->{content} }) {
                if ($block->{type} eq 'text') {
                    $text .= $block->{text};
                }
                elsif ($block->{type} eq 'tool_use') {
                    push @tool_calls, {
                        id       => $block->{id},
                        type     => 'function',
                        function => {
                            name      => $block->{name},
                            arguments => MiniJSON::encode($block->{input} || {}),
                        },
                    };
                }
            }
            my $m = { role => 'assistant', content => $text };
            $m->{tool_calls} = \@tool_calls if @tool_calls;
            push @out, $m;
        }
        else {
            # user 側のブロック = run_tool の結果(tool_result)。
            # OpenAIでは1件ずつ role=tool の独立メッセージにする。
            for my $block (@{ $msg->{content} }) {
                if ($block->{type} eq 'tool_result') {
                    push @out, {
                        role         => 'tool',
                        tool_call_id => $block->{tool_use_id},
                        content      => $block->{content},
                    };
                }
                elsif ($block->{type} eq 'text') {
                    push @out, { role => 'user', content => $block->{text} };
                }
            }
        }
    }

    my @tool_defs = map {
        +{ type => 'function', function => {
            name        => $_->{name},
            description => $_->{description},
            parameters  => $_->{input_schema},
        } }
    } @$tools;

    my $req = {
        model      => $MODEL,
        messages   => \@out,
        max_tokens => $MAX_TOKENS,
    };
    $req->{tools} = \@tool_defs if @tool_defs;
    return $req;
}

sub parse_response {
    my ($resp) = @_;
    return parse_response_gemini($resp)   if $PROVIDER eq 'gemini';
    return parse_response_openai($resp)   if $PROVIDER eq 'openai';
    return parse_response_anthropic($resp);
}

sub parse_response_openai {
    my ($resp) = @_;
    if ($resp->{error}) {
        my $e = $resp->{error};
        die "API error / APIエラー: " . (ref $e ? MiniJSON::encode($e) : $e) . "\n";
    }
    my $msg = $resp->{choices} && $resp->{choices}[0] && $resp->{choices}[0]{message};
    die "API error: no choices in response / 応答に choices がありません: " . MiniJSON::encode($resp) . "\n" unless $msg;

    my @blocks;
    if (defined $msg->{content} && $msg->{content} ne '') {
        push @blocks, { type => 'text', text => $msg->{content} };
    }
    for my $tc (@{ $msg->{tool_calls} || [] }) {
        my $args = $tc->{function}{arguments};
        my $input = eval { MiniJSON::decode($args) } || {};
        push @blocks, {
            type  => 'tool_use',
            id    => $tc->{id} || ('call-' . scalar(@blocks)),
            name  => $tc->{function}{name},
            input => $input,
        };
    }
    return @blocks;
}

sub parse_response_anthropic {
    my ($resp) = @_;
    if ($resp->{type} && $resp->{type} eq 'error') {
        die "API error / APIエラー: " . MiniJSON::encode($resp) . "\n";
    }
    return @{ $resp->{content} || [] };
}

my $gemini_call_seq = 0;

sub parse_response_gemini {
    my ($resp) = @_;
    if ($resp->{error}) {
        die "API error / APIエラー: " . MiniJSON::encode($resp->{error}) . "\n";
    }
    my $candidate = $resp->{candidates} && $resp->{candidates}[0];
    my @blocks;
    for my $part (@{ ($candidate && $candidate->{content}{parts}) || [] }) {
        # Geminiがthinking機能を使っている時、応答の中に「思考の途中経過」を
        # 表す part が混ざって返ってくることがある(thought: trueの印が付く)。
        # これは本来ユーザーに見せる最終回答ではなく内部の下書きなので、
        # このまま素通しすると「クリ→クリー→クリーム→…」のように、考えが
        # 変わるたびに書き直された跡がそのまま画面に出てしまう(実機の
        # PowerBook G4でこの症状が報告され、原因はこれだと判明した)。
        # thoughtSignature(継続のための署名)とは別物なので、こちらは
        # 単純にスキップして最終回答のpartだけを拾う。
        next if $part->{thought};
        if (defined $part->{text}) {
            my $block = { type => 'text', text => $part->{text} };
            $block->{thought_signature} = $part->{thoughtSignature} if defined $part->{thoughtSignature};
            push @blocks, $block;
        }
        elsif ($part->{functionCall}) {
            $gemini_call_seq++;
            my $block = {
                type  => 'tool_use',
                # GeminiのfunctionCallには本来idが無いので、tool_resultを
                # 送り返す時にAnthropic形式の内部表現と揃えるための代用ID
                id    => "gemini-call-$gemini_call_seq",
                name  => $part->{functionCall}{name},
                input => $part->{functionCall}{args} || {},
            };
            # 次のターンでfunctionCallを送り返す時にそのまま付け直す
            # (build_request_geminiの対応するelsif参照)
            $block->{thought_signature} = $part->{thoughtSignature} if defined $part->{thoughtSignature};
            push @blocks, $block;
        }
    }
    return @blocks;
}

# ------------------------------------------------------------------
# ツール定義とツール実行
# ------------------------------------------------------------------
my @TOOLS = (
    {
        name => 'read_file',
        description => 'ファイルの内容を読み取る',
        input_schema => {
            type => 'object',
            properties => { path => { type => 'string', description => '読み取るファイルのパス' } },
            required => ['path'],
        },
    },
    {
        name => 'write_file',
        description => 'ファイルに内容を書き込む(上書き)',
        input_schema => {
            type => 'object',
            properties => {
                path    => { type => 'string', description => '書き込み先のパス' },
                content => { type => 'string', description => '書き込む内容' },
            },
            required => ['path', 'content'],
        },
    },
    {
        name => 'list_dir',
        description => 'ディレクトリの内容を一覧表示する',
        input_schema => {
            type => 'object',
            properties => { path => { type => 'string', description => '一覧表示するディレクトリ(省略時はカレント)' } },
            required => [],
        },
    },
    {
        name => 'run_shell',
        description => 'シェルコマンドを実行し、標準出力/標準エラーを返す',
        input_schema => {
            type => 'object',
            properties => { command => { type => 'string', description => '実行するシェルコマンド' } },
            required => ['command'],
        },
    },
);

sub confirm {
    my ($msg) = @_;
    print "\n[Confirm / 確認] $msg\nProceed? / 実行しますか? [y/N] ";
    my $ans = read_line_interactive('', 0);
    return defined($ans) && $ans =~ /^y/i;
}

# 回答をタイプライター風に少しずつ表示する。速い端末だと一気に流れて
# 読めない、という実機(PowerBook G4)の声への対応。CLAUDE_TYPE_DELAY
# (1文字あたりの秒数)で速さを調整でき、0 にすると即時表示(従来の
# 挙動)に戻る。改行では少し長めに止めて、行が「置かれた」感じを出す。
# select(undef,undef,undef,$t) は Time::HiRes なしで使える小数秒スリープ。
sub slow_print {
    my ($text) = @_;
    my $delay = $ENV{CLAUDE_TYPE_DELAY};
    $delay = 0.006 unless defined $delay && $delay ne '';
    $delay = 0 + $delay;
    if ($delay <= 0) {
        print $text;
        return;
    }
    for my $ch (split //, $text) {
        print $ch;
        select(undef, undef, undef, $ch eq "\n" ? $delay * 12 : $delay);
    }
}

# ------------------------------------------------------------------
# Gemini APIキー取得支援(キーが無いまま起動された時)
# ------------------------------------------------------------------
# 番号付きの手順を表示し、希望すればブラウザで取得ページを開き、貼り
# 付けられたキーをその場で実際にAPIへ投げて検証する。成功したらキー
# 文字列を返す(呼び出し側が $ENV{GEMINI_API_KEY} にセットして
# configure_provider を呼ぶ)。中止・失敗時は undef。
sub gemini_key_setup {
    my $url = 'https://ai.google.dev/gemini-api/docs/api-key';
    print <<"GUIDE";

──────────────────────────────────────────────
 Get a Gemini API key  /  Gemini APIキーの取得
   (free tier, no credit card  /  無料・カード登録不要)
──────────────────────────────────────────────
 GEMINI_API_KEY is not set yet. Here is how to get a free key:

  1. Open this page in a browser:
       $url
  2. Sign in with a Google account (top right)
  3. Click the blue "Get a Gemini API key" button
     -> it takes you to Google AI Studio, "API keys"
  4. Click "Create API key" (top right)
  5. In the "Create API key" dialog, leave the defaults
     (key name as-is, project "Default Gemini Project")
     and click "Create API key" / "Create key"
  6. Copy the string it shows (starts with AIza...)

 GEMINI_API_KEY がまだ設定されていません。次の手順で無料のキーが取れます:

  1. ブラウザで上のページを開く
  2. 右上の「ログイン」からGoogleアカウントでログイン
  3. 青いボタン「Gemini API キーを作成または表示する」をクリック
     → Google AI Studio の「API キー」ページに移動します
  4. 右上の「API キーを作成」をクリック
  5. 「新しいキーを作成する」ダイアログはそのままでOK
     (キー名そのまま / プロジェクト「Default Gemini Project」のまま)
     「キーを作成」をクリック
  6. 表示された AIza… で始まる文字列をコピー

GUIDE

    if (-x '/usr/bin/open') {
        print "  Open this page in your browser now? / ブラウザで開きますか? [Y/n] ";
        my $a = read_line_interactive('', 0);
        return undef unless defined $a;
        if ($a !~ /^\s*n/i) {
            my $rc = system('open', $url);
            print $rc == 0
                ? "  -> opened. / 開きました。\n"
                : "  -> could not open it automatically; open the URL above by hand.\n     自動では開けませんでした。上のURLを手で開いてください。\n";
        }
    }

    for my $attempt (1 .. 3) {
        my $key = read_secret_or_cancel(
            "\n  Paste the key and press Enter (Esc or Ctrl+C to cancel)\n"
          . "  取得したキーを貼り付けて Enter(Esc または Ctrl+C で中止)\n  key / APIキー> ");
        return undef unless defined $key;
        $key =~ s/\A[\s"']+//;
        $key =~ s/[\s"']+\z//;
        if ($key eq '') {
            print "  Nothing entered. / 何も入力されていません。\n";
            next;
        }
        if ($key !~ /\AAIza[0-9A-Za-z_\-]{20,}\z/) {
            print "  * That does not look like a Gemini key (starts with AIza, ~39 chars).\n";
            print "    Gemini のキー(AIza… で始まる約39文字)と形が違うようです。\n";
            print "    Try it anyway? / それでも試しますか? [y/N] ";
            my $a = read_line_interactive('', 0);
            next unless defined $a && $a =~ /^\s*y/i;
        }

        print "  Checking the key... / キーを確認しています...\n";
        my ($status, $detail) = _validate_gemini_key($key);
        if ($status eq 'ok') {
            print "  OK - the key works. / このキーで接続できました。\n";
            _maybe_save_gemini_key($key);
            return $key;
        }
        elsif ($status eq 'skip') {
            print "  (verification skipped: $detail / 検証はスキップしました)\n";
            _maybe_save_gemini_key($key);
            return $key;
        }
        elsif ($status eq 'bad_key') {
            print "  X - the key was rejected ($detail).\n";
            print "      このキーは受け付けられませんでした。\n";
            print "      Check for a copy/paste slip and that the whole key is there.\n";
            print "      コピーミスがないか、キー全体が入っているか確認してください。\n";
        }
        elsif ($status eq 'api_disabled') {
            print "  X - the key is valid but the Generative Language API is not enabled ($detail).\n";
            print "      キーは有効ですが Generative Language API が有効になっていません。\n";
            print "      Recreate the key in AI Studio, or wait a bit and retry.\n";
            print "      AI Studio でキーを作り直すか、少し待ってから再度お試しください。\n";
        }
        else {
            print "  X - could not reach the API ($detail).\n";
            print "      接続を確認できませんでした。\n";
            print "      Check that you are online. / ネットワークに繋がっているか確認してください。\n";
        }
        print "  (" . (3 - $attempt) . " left / 残り " . (3 - $attempt) . " 回)\n" if $attempt < 3;
    }
    print "\n  Could not set up a key. / キーの設定に成功しませんでした。\n";
    return undef;
}

# 貼り付けられたキーを Generative Language API のモデル一覧エンドポイントに
# 投げて有効性を確認する。戻り値: ('ok'|'bad_key'|'api_disabled'|'network'|'skip', 詳細)
sub _validate_gemini_key {
    my ($key) = @_;
    return ('skip', 'curl not found')   unless -x $CURL;
    return ('skip', 'cacert not found') unless -f $CACERT;

    my $tmp_resp   = "/tmp/claude-agent-keychk-resp-$$.json";
    my $tmp_config = "/tmp/claude-agent-keychk-cfg-$$.txt";
    open(my $cf, '>', $tmp_config) or return ('network', "cannot create temp file: $!");
    chmod 0600, $tmp_config;
    print $cf qq(url = "https://generativelanguage.googleapis.com/v1beta/models"\n);
    print $cf qq(header = "x-goog-api-key: $key"\n);
    print $cf qq(cacert = "$CACERT"\n);
    print $cf qq(output = "$tmp_resp"\n);
    print $cf qq(write-out = "%{http_code}"\n);
    print $cf qq(max-time = "20"\n);
    print $cf qq(silent\n);
    print $cf qq(show-error\n);
    close $cf;

    my $http = `@{[quote($CURL)]} -K @{[quote($tmp_config)]} 2>/dev/null`;
    unlink $tmp_config;
    my $body = '';
    if (open(my $rf, '<', $tmp_resp)) { local $/; $body = <$rf>; close $rf; }
    unlink $tmp_resp;
    $body = '' unless defined $body;
    $http = '' unless defined $http;

    return ('ok', "HTTP $http")            if $http =~ /^2\d\d$/;
    return ('network', 'no response from curl') if $http eq '' || $http eq '000';
    return ('bad_key', "HTTP $http")       if $body =~ /API_KEY_INVALID/ || $http eq '400';
    return ('api_disabled', "HTTP $http")  if $body =~ /SERVICE_DISABLED|PERMISSION_DENIED|has not been used|is disabled/;
    return ('bad_key', "HTTP $http");
}

# キーを ~/.claude-agent-env に保存するか尋ね、承諾なら既存の
# GEMINI_API_KEY 行を除いてから追記する。
sub _maybe_save_gemini_key {
    my ($key) = @_;
    print "\n  Save this key to $ENV_FILE_PATH so future runs pick it up automatically?\n";
    print "  このキーを $ENV_FILE_PATH に保存して、次回から自動で使えるようにしますか? [Y/n] ";
    my $a = read_line_interactive('', 0);
    return unless defined $a;
    return if $a =~ /^\s*n/i;

    my @keep;
    if (open(my $rf, '<', $ENV_FILE_PATH)) {
        while (my $l = <$rf>) {
            next if $l =~ /^\s*export\s+GEMINI_API_KEY=/;
            push @keep, $l;
        }
        close $rf;
    }
    push @keep, "export GEMINI_API_KEY=$key\n";
    if (open(my $wf, '>', $ENV_FILE_PATH)) {
        print $wf @keep;
        close $wf;
        chmod 0600, $ENV_FILE_PATH;
        print "  -> saved. It will be loaded automatically from now on.\n";
        print "     保存しました。次回からは自動で読み込まれます。\n";
    }
    else {
        print "  -> could not save (cannot write $ENV_FILE_PATH).\n";
        print "     保存できませんでした。手動で次の行を追加してください:\n";
        print "       export GEMINI_API_KEY=$key\n";
    }
}

# APIキーのような秘密の値を1行、画面に表示せずに読み取る。
# read_line_interactiveと違い矢印キー入力には対応せず(APIキーの貼り付け
# だけを想定)、代わりにEscかCtrl+Cのどちらか1発でその場でundefを返して
# キャンセルできるようにしてある(Escは「未確定の入力を取り消す」の
# 定番、Ctrl+Cは端末での「操作を中断する」の定番 — どちらの習慣の人でも
# 迷わないように両対応)。ここではEscの後に他のバイトが続くかどうかを
# 見ておらず、ESC単体を常にキャンセル扱いにしている — 矢印キーなどの
# ESC始まりのエスケープシーケンスを解釈する必要が無い(単純な1行入力
# しか受け付けない)場面だからこそ成立する簡略化。stty rawモードでは
# ISIGも切れているので、Ctrl+C(0x03)は本物のSIGINTにはならず、ただの
# 1バイトとしてここに届く。
# 戻り値: 入力された文字列(生バイト、改行なし)。キャンセル時はundef。
sub read_secret_or_cancel {
    my ($prompt) = @_;
    print $prompt;

    my $orig_stty = `stty -g`;
    chomp $orig_stty;
    system('stty', 'raw', '-echo', '-opost');

    my $buf = '';
    my $cancelled = 0;
    while (1) {
        my $ch;
        my $n = sysread(STDIN, $ch, 1);
        last unless defined $n && $n > 0;
        my $b = ord($ch);
        if ($b == 0x1b || $b == 0x03) {  # Esc または Ctrl+C -> キャンセル
            $cancelled = 1;
            last;
        }
        elsif ($b == 0x0d || $b == 0x0a) {  # Enter
            last;
        }
        elsif ($b == 0x7f || $b == 0x08) {  # Backspace/Delete
            substr($buf, -1, 1, '') if length($buf) > 0;
        }
        elsif ($b >= 0x20) {
            $buf .= $ch;
        }
        # それ以外の制御バイトは無視
    }

    system('stty', $orig_stty) if defined $orig_stty && $orig_stty ne '';
    print "\n";
    return $cancelled ? undef : $buf;
}

# ------------------------------------------------------------------
# 行編集(矢印キー対応の簡易readline)
#
# 標準の <STDIN> はカーソル移動機能を持たないため、矢印キーを押すと
# ターミナルが送る生のエスケープシーケンス(ESC [ C など)がそのまま
# 文字として画面に出てしまう。これを避けるため、stty で端末をraw
# モードにし、1バイトずつ読みながら簡易的な行編集(←→移動、
# Backspace、↑↓での履歴呼び出し)を自前で実装する。
# 外部CPANモジュール(Term::ReadLineなど)には依存しない。
# ------------------------------------------------------------------
{
    my @HISTORY;

    # デバッグ用: $ENV{CLAUDE_DEBUG_INPUT}にファイルパスを設定すると、
    # read_line_interactiveが実際に受け取った生バイトを1行ずつ追記する。
    # 実機でIME入力時に何が届いているか調べるための一時的な仕組み。
    my $_dbg_last_t;
    sub _debug_log {
        return unless $ENV{CLAUDE_DEBUG_INPUT};
        open(my $fh, '>>', $ENV{CLAUDE_DEBUG_INPUT}) or return;
        # 各行の先頭に「前回のログからの経過秒」を付ける。IME確定の直後に
        # 勝手にEnterが入るのか、それとも間が空いてから入るのか(=別経路)を
        # 切り分けるため。Time::HiResはPerl 5.8のコアなので追加依存にならない。
        my $dt = '';
        if (eval { require Time::HiRes; 1 }) {
            my $now = Time::HiRes::time();
            $dt = defined $_dbg_last_t ? sprintf('+%.3f ', $now - $_dbg_last_t) : '+0.000 ';
            $_dbg_last_t = $now;
        }
        # @_ の要素は呼び出し側の引数のエイリアスで、文字列リテラルが
        # そのまま渡ってくることもある。それを直接 s/// で書き換えると
        # 「Modification of a read-only value attempted」で落ちる
        # (実際に一度これでプログラムが起動直後に死んだ)。必ず新しい
        # 変数にコピーしてから加工する。
        my $msg = join('', @_);
        $msg =~ s/^/$dt/mg if $dt ne '';
        print $fh $msg;
        close $fh;
    }

    # UTF-8の先頭バイトからその文字が何バイトかを返す
    sub _utf8_char_len {
        my ($byte) = @_;
        my $b = ord($byte);
        return 1 if $b < 0x80;
        return 2 if ($b & 0xE0) == 0xC0;
        return 3 if ($b & 0xF0) == 0xE0;
        return 4 if ($b & 0xF8) == 0xF0;
        return 1;  # 不正なバイト列は1バイトずつ進める
    }

    # Unicodeの「East Asian Ambiguous(曖昧幅)」文字の範囲(開始,終了の組、
    # 昇順)。× ÷ ± ° … → ① ○ ※ α π √ ∞ や罫線など、端末によって半角でも
    # 全角でも表示されうる文字。日本語環境のTerminal.app(Tigerの「日本語/
    # 中国語などにワイドグリフを使用」設定など)はこれらを全角幅で描く。
    # 以前はこれらを常に半角(幅1)と決め打ちしていたため、質問に「×」や
    # 「π」が混ざると、こちらの「今何行目か」の計算と実際の画面がずれ、
    # 打ちかけの行が消されずに残って重なり、Enter後に回答の上へ質問の
    # 断片や余分な空行として残る不具合になっていた(スクロールバックにも
    # 焼き付くので、スクロールバーが急に短くなる)。
    my @AMBIGUOUS_RANGES = (
        0x00A1,0x00A1, 0x00A4,0x00A4, 0x00A7,0x00A8, 0x00AA,0x00AA, 0x00AE,0x00AE,
        0x00B0,0x00B4, 0x00B6,0x00BA, 0x00BC,0x00BF, 0x00C6,0x00C6, 0x00D0,0x00D0,
        0x00D7,0x00D8, 0x00DE,0x00E1, 0x00E6,0x00E6, 0x00E8,0x00EA, 0x00EC,0x00ED,
        0x00F0,0x00F0, 0x00F2,0x00F3, 0x00F7,0x00FA, 0x00FC,0x00FC, 0x00FE,0x00FE,
        0x0101,0x0101, 0x0111,0x0111, 0x0113,0x0113, 0x011B,0x011B, 0x0126,0x0127,
        0x012B,0x012B, 0x0131,0x0133, 0x0138,0x0138, 0x013F,0x0142, 0x0144,0x0144,
        0x0148,0x014B, 0x014D,0x014D, 0x0152,0x0153, 0x0166,0x0167, 0x016B,0x016B,
        0x01CE,0x01CE, 0x01D0,0x01D0, 0x01D2,0x01D2, 0x01D4,0x01D4, 0x01D6,0x01D6,
        0x01D8,0x01D8, 0x01DA,0x01DA, 0x01DC,0x01DC, 0x0251,0x0251, 0x0261,0x0261,
        0x02C4,0x02C4, 0x02C7,0x02C7, 0x02C9,0x02CB, 0x02CD,0x02CD, 0x02D0,0x02D0,
        0x02D8,0x02DB, 0x02DD,0x02DD, 0x02DF,0x02DF, 0x0391,0x03A1, 0x03A3,0x03A9,
        0x03B1,0x03C1, 0x03C3,0x03C9, 0x0401,0x0401, 0x0410,0x044F, 0x0451,0x0451,
        0x2010,0x2010, 0x2013,0x2016, 0x2018,0x2019, 0x201C,0x201D, 0x2020,0x2022,
        0x2024,0x2027, 0x2030,0x2030, 0x2032,0x2033, 0x2035,0x2035, 0x203B,0x203B,
        0x203E,0x203E, 0x2074,0x2074, 0x207F,0x207F, 0x2081,0x2084, 0x20AC,0x20AC,
        0x2103,0x2103, 0x2105,0x2105, 0x2109,0x2109, 0x2113,0x2113, 0x2116,0x2116,
        0x2121,0x2122, 0x2126,0x2126, 0x212B,0x212B, 0x2153,0x2154, 0x215B,0x215E,
        0x2160,0x216B, 0x2170,0x2179, 0x2189,0x2189, 0x2190,0x2199, 0x21B8,0x21B9,
        0x21D2,0x21D2, 0x21D4,0x21D4, 0x21E7,0x21E7, 0x2200,0x2200, 0x2202,0x2203,
        0x2207,0x2208, 0x220B,0x220B, 0x220F,0x220F, 0x2211,0x2211, 0x2215,0x2215,
        0x221A,0x221A, 0x221D,0x2220, 0x2223,0x2223, 0x2225,0x2225, 0x2227,0x222C,
        0x222E,0x222E, 0x2234,0x2237, 0x223C,0x223D, 0x2248,0x2248, 0x224C,0x224C,
        0x2252,0x2252, 0x2260,0x2261, 0x2264,0x2267, 0x226A,0x226B, 0x226E,0x226F,
        0x2282,0x2283, 0x2286,0x2287, 0x2295,0x2295, 0x2299,0x2299, 0x22A5,0x22A5,
        0x22BF,0x22BF, 0x2312,0x2312, 0x2460,0x24E9, 0x24EB,0x254B, 0x2550,0x2573,
        0x2580,0x258F, 0x2592,0x2595, 0x25A0,0x25A1, 0x25A3,0x25A9, 0x25B2,0x25B3,
        0x25B6,0x25B7, 0x25BC,0x25BD, 0x25C0,0x25C1, 0x25C6,0x25C8, 0x25CB,0x25CB,
        0x25CE,0x25D1, 0x25E2,0x25E5, 0x25EF,0x25EF, 0x2605,0x2606, 0x2609,0x2609,
        0x260E,0x260F, 0x261C,0x261C, 0x261E,0x261E, 0x2640,0x2640, 0x2642,0x2642,
        0x2660,0x2661, 0x2663,0x2665, 0x2667,0x266A, 0x266C,0x266D, 0x266F,0x266F,
        0x269E,0x269F, 0x26BF,0x26BF, 0x26C6,0x26CD, 0x26CF,0x26D3, 0x26D5,0x26E1,
        0x26E3,0x26E3, 0x26E8,0x26E9, 0x26EB,0x26F1, 0x26F4,0x26F4, 0x26F6,0x26F9,
        0x26FB,0x26FC, 0x26FE,0x26FF, 0x273D,0x273D, 0x2776,0x277F, 0x2B56,0x2B59,
        0xFFFD,0xFFFD,
    );

    # 曖昧幅文字を全角(2)で扱うかどうかを、文字の系統ごとに持つ。端末に
    # よっては「ラテン文字系(×など)は半角、記号類(→など)は全角」のように
    # 混在することがあるため、系統ごとに実際の端末で実測する
    # (_measure_ambiguous_width参照)。実測前・実測失敗時は従来通り半角。
    # 環境変数 CLAUDE_AMBIGUOUS_WIDE=1/0 で全系統を強制指定もできる。
    my %AMB_WIDE = (latin => 0, greek => 0, symbol => 0);
    my $amb_measured = 0;
    if (defined $ENV{CLAUDE_AMBIGUOUS_WIDE} && $ENV{CLAUDE_AMBIGUOUS_WIDE} ne '') {
        my $v = $ENV{CLAUDE_AMBIGUOUS_WIDE} ? 1 : 0;
        $AMB_WIDE{$_} = $v for keys %AMB_WIDE;
        $amb_measured = 1;   # 指定があれば実測しない
    }

    sub _amb_group {
        my ($cp) = @_;
        return $cp < 0x0370 ? 'latin' : $cp < 0x0500 ? 'greek' : 'symbol';
    }

    sub _is_ambiguous {
        my ($cp) = @_;
        return 0 if $cp < 0xA1;
        # 範囲表を二分探索
        my ($lo, $hi) = (0, @AMBIGUOUS_RANGES / 2 - 1);
        while ($lo <= $hi) {
            my $mid = int(($lo + $hi) / 2);
            if    ($cp < $AMBIGUOUS_RANGES[$mid * 2])     { $hi = $mid - 1; }
            elsif ($cp > $AMBIGUOUS_RANGES[$mid * 2 + 1]) { $lo = $mid + 1; }
            else  { return 1; }
        }
        return 0;
    }

    # デコード済みの1文字を受け取り、ターミナル上での表示幅(半角=1/全角=2)を返す
    sub _char_width {
        my ($ch) = @_;
        my $cp = ord($ch);
        return 2 if (
            ($cp >= 0x1100 && $cp <= 0x115F) ||
            ($cp >= 0x2E80 && $cp <= 0xA4CF) ||
            ($cp >= 0xAC00 && $cp <= 0xD7A3) ||
            ($cp >= 0xF900 && $cp <= 0xFAFF) ||
            ($cp >= 0xFF00 && $cp <= 0xFF60) ||
            ($cp >= 0xFFE0 && $cp <= 0xFFE6)
        );
        return 2 if _is_ambiguous($cp) && $AMB_WIDE{_amb_group($cp)};
        return 1;
    }

    # 曖昧幅文字が、この端末で実際に何マスで描かれるかを実測する(最初の
    # プロンプトで1回だけ)。今いる行の先頭で見本の1文字を表示し、CPRで
    # カーソルの列を問い合わせ、表示幅=列-1として判定、すぐ行を消す。
    # 1文字だけなので折り返しもスクロールも起きない。raw mode中に呼ぶこと。
    sub _measure_ambiguous_width {
        my ($pending_ref) = @_;
        return if $amb_measured;
        $amb_measured = 1;
        my %sample = (latin => "\x{00D7}", greek => "\x{03B1}", symbol => "\x{2192}");  # × α →
        for my $g (sort keys %sample) {
            print "\r\x1b[K", $sample{$g};
            my ($row, $col) = _query_cursor_pos($pending_ref);
            if (defined $col) {
                $AMB_WIDE{$g} = ($col - 1 >= 2) ? 1 : 0;
            }
            _debug_log(sprintf("[amb] %s sample: col=%s -> wide=%d\n",
                $g, defined $col ? $col : 'undef', $AMB_WIDE{$g}));
        }
        print "\r\x1b[K";
    }

    # デコード済みのPerl文字列を受け取り、ターミナル上での表示幅
    # (半角=1/全角=2)の合計を返す
    sub _display_width_chars {
        my ($text) = @_;
        my $w = 0;
        $w += _char_width($_) for split //, $text;
        return $w;
    }

    # 与えられたUTF-8バイト列の、ターミナル上での表示幅を返す
    sub _display_width {
        my ($bytes) = @_;
        return 0 if $bytes eq '';
        return _display_width_chars(decode('UTF-8', $bytes, FB_DEFAULT));
    }

    # ターミナルの(行数, 桁数)を返す(取得できない、または0の場合はフォールバック)。
    #
    # 一部の環境(実機のPowerMac G4で確認: Mac OS X 10.4.0, ビルド8A428)では
    # `stty size` が正常時でも "0 0" を返すことがある。0を桁数としてそのまま
    # 使うと、_walk_position が常に(0,0)を返すようになり、カーソルを行頭に
    # 固定してしまう(カーソルキーでの編集後、Backspaceが意図と違う文字を
    # 消すバグの原因になっていた)。0以下は無効な値として弾く。
    sub _term_size {
        my $wh = `stty size 2>/dev/null`;
        if ($wh =~ /^\s*(\d+)\s+(\d+)\s*$/ && $2 > 0) {
            my ($rows, $cols) = ($1, $2);
            return ($rows > 0 ? $rows : 24, $cols);
        }
        return (24, 80);
    }

    # 端末の今の大きさ(行, 桁)を ioctl(TIOCGWINSZ) で直接読む。`stty size` の
    # ように毎回プロセスを起動しないので、キー入力のたびに呼んでも軽い。
    # 読めなければ空リストを返す(呼び出し側は大きさの変化を追わないだけ)。
    sub _winsize_now {
        my $ws = "\0" x 8;
        my $TIOCGWINSZ = 0x40087468;   # Mac OS X(Darwin)での値
        return () unless ioctl(STDIN, $TIOCGWINSZ, $ws);
        my ($rows, $cols) = unpack('S2', $ws);
        return () unless $rows && $cols;
        return ($rows, $cols);
    }

    # カーソルの「今の行番号」(1始まり)を端末に直接問い合わせる(CPR、
    # `\x1b[6n` → 端末が `\x1b[<行>;<列>R` を返す、VT100の頃からある標準機能)。
    # 応答が来ない・壊れた環境(端末が対応していない、標準入力が本物の端末
    # ではない、等)でも固まらないよう、必ずタイムアウト付きで待つ。取得
    # できなければundefを返し、呼び出し側は「分からない」前提で処理を続ける。
    #
    # 重要: この問い合わせの待ち時間中に、ユーザーが実際にキーを押し始める
    # ことがある(前のターンの応答が終わった直後など)。読んだバイトが
    # 「CPR応答の形」と1バイトでも食い違った時点で、そこまで読んだバイトを
    # 全部 $pending_ref に戻す。CPR応答のふりをした本物の入力を誤って
    # 飲み込んでしまわないようにするための、フォーマットの厳密な検証。
    sub _query_cursor_row {
        my ($pending_ref) = @_;
        print "\x1b[6n";
        my $deadline = time() + 0.3;
        my @consumed;

        my $read_raw = sub {
            my $remain = $deadline - time();
            return undef if $remain <= 0;
            my $rin = '';
            vec($rin, fileno(STDIN), 1) = 1;
            my $nfound = select(my $rout = $rin, undef, undef, $remain);
            return undef unless $nfound;
            my $ch;
            my $n = sysread(STDIN, $ch, 1);
            return (defined $n && $n > 0) ? $ch : undef;
        };
        my $give_up = sub {
            unshift @$pending_ref, @consumed;
            return undef;
        };

        my $c = $read_raw->();
        return $give_up->() unless defined $c;
        push @consumed, $c;
        return $give_up->() unless $c eq "\x1b";

        $c = $read_raw->();
        return $give_up->() unless defined $c;
        push @consumed, $c;
        return $give_up->() unless $c eq '[';

        my $row = '';
        while (1) {
            $c = $read_raw->();
            return $give_up->() unless defined $c;
            push @consumed, $c;
            last if $c eq ';';
            return $give_up->() unless $c =~ /[0-9]/;
            $row .= $c;
        }
        return $give_up->() if $row eq '';

        while (1) {
            $c = $read_raw->();
            return $give_up->() unless defined $c;
            push @consumed, $c;
            last if $c eq 'R';
            return $give_up->() unless $c =~ /[0-9]/;
        }

        return $row + 0;
    }

    # _query_cursor_rowと同じだが、列番号も一緒に返す。端末の実際の
    # 行数・桁数をカーソル移動で実測する_probe_terminal_size用。
    sub _query_cursor_pos {
        my ($pending_ref) = @_;
        print "\x1b[6n";
        my $deadline = time() + 0.3;
        my @consumed;

        my $read_raw = sub {
            my $remain = $deadline - time();
            return undef if $remain <= 0;
            my $rin = '';
            vec($rin, fileno(STDIN), 1) = 1;
            my $nfound = select(my $rout = $rin, undef, undef, $remain);
            return undef unless $nfound;
            my $ch;
            my $n = sysread(STDIN, $ch, 1);
            return (defined $n && $n > 0) ? $ch : undef;
        };
        my $give_up = sub {
            unshift @$pending_ref, @consumed;
            return (undef, undef);
        };

        my $c = $read_raw->();
        return $give_up->() unless defined $c;
        push @consumed, $c;
        return $give_up->() unless $c eq "\x1b";

        $c = $read_raw->();
        return $give_up->() unless defined $c;
        push @consumed, $c;
        return $give_up->() unless $c eq '[';

        my $row = '';
        while (1) {
            $c = $read_raw->();
            return $give_up->() unless defined $c;
            push @consumed, $c;
            last if $c eq ';';
            return $give_up->() unless $c =~ /[0-9]/;
            $row .= $c;
        }
        return $give_up->() if $row eq '';

        my $col = '';
        while (1) {
            $c = $read_raw->();
            return $give_up->() unless defined $c;
            push @consumed, $c;
            last if $c eq 'R';
            return $give_up->() unless $c =~ /[0-9]/;
            $col .= $c;
        }
        return $give_up->() if $col eq '';

        return ($row + 0, $col + 0);
    }

    # 端末の本当の行数・桁数を、`stty size`に頼らずカーソル移動+CPRで直接
    # 実測する。PowerMac G4で`stty size`が"0 0"を返す不具合が見つかったのに
    # 続き、実機のPowerBook G4では"0 0"ではなく、実際のウィンドウより明らかに
    # 小さい行数を返す個体があることが実機ログで判明した(44行のウィンドウ
    # なのに32行と判定され、まだ十分余裕があるのに折り返し回避の改行を
    # 早々に挿入してしまっていた)。`stty size`はptyドライバ側の値を返すだけ
    # で、端末エミュレータが実際に表示している行数・桁数とズレることがある。
    # 代わりに、カーソルを画面外の彼方(行999・列999)へ動かしてから位置を
    # 問い合わせると、端末は必ず実際の右下角にクランプする(VT100系の標準
    # 挙動)ので、これで正確な行数・桁数が直接分かる。問い合わせ後は元の
    # 位置へカーソルを戻す。返り値は(実測した行数, 実測した桁数, 最初に
    # 問い合わせた時のカーソル行=$start_row用)。CPR自体に応答がない環境
    # ではいずれもundefを返し、呼び出し側は`stty size`にフォールバックする。
    sub _probe_terminal_size {
        my ($pending_ref) = @_;
        my ($row0, $col0) = _query_cursor_pos($pending_ref);
        _debug_log(sprintf("[probe] initial pos: row=%s col=%s\n",
            defined $row0 ? $row0 : 'undef', defined $col0 ? $col0 : 'undef'));
        return (undef, undef, undef) unless defined $row0;
        # 4桁(9999)だと、実機の一部端末(パラメータの桁数を決め打ちで想定して
        # いる古い実装)でCPRの応答が返って来ない事例が見つかったため、
        # より無難な3桁(500)に下げた。実在するどの端末もまず500行/桁を
        # 超えないので、実測用としては十分すぎる大きさ。
        print "\x1b[500;500H";
        my ($max_row, $max_col) = _query_cursor_pos($pending_ref);
        _debug_log(sprintf("[probe] after CUP 500;500: max_row=%s max_col=%s\n",
            defined $max_row ? $max_row : 'undef', defined $max_col ? $max_col : 'undef'));
        print "\x1b[${row0};${col0}H";
        return (undef, undef, $row0) unless defined $max_row;

        # 実機ログで確認: プロンプトが立て続けに始まる(例えば空Enterの直後に
        # 次の入力が始まる)と、直前の問い合わせの応答がまだ届いている途中
        # だったり、逆に今回の応答がまだ来ていなかったりして、CPRの応答が
        # 前後で混線することがある。この時、厳密な文法チェック自体は通って
        # しまう(ESC [ 数字 ; 数字 R の形にはなっている)せいで、"桁数1"の
        # ようなあり得ない値をそのまま実測結果として採用してしまい、そこから
        # 1文字ごとに折り返し・改行が起きる大惨事になっていた。実在するどんな
        # 端末でも、行数・桁数がこんなに小さいことはまず無いので、明らかに
        # おかしい値は「実測失敗」として扱い、stty sizeへフォールバックする。
        if ($max_row < 3 || $max_col < 10) {
            _debug_log(sprintf("[probe] measured size looks implausible (%dx%d), discarding\n",
                $max_row, $max_col));
            return (undef, undef, $row0);
        }
        return ($max_row, $max_col, $row0);
    }

    # デコード済みの文字列$textを桁数$colsの端末に描画した直後に、
    # カーソルが位置する(0始まりの行, 0始まりの列)を返す。
    #
    # 単純に合計幅を桁数で割るのではなく、1文字ずつ実際に置いていく形で
    # 計算する。全角文字(幅2)が行末にちょうど1マスだけ余っている状態で
    # 現れた場合、実際の端末はその文字を半分だけ描画したりはせず、
    # 丸ごと次の行へ送る(結果、その行の最後の1マスは空白のまま残る)。
    # 合計幅だけを見る計算ではこの「端数」を考慮できず、日本語入力を
    # 続けるうちにズレが蓄積して表示が崩れていくバグの原因になっていた。
    #
    # ターミナルの折り返しは、行末に達しても次の文字が来るまで改行しない
    # "遅延ラップ"仕様のため、ちょうど桁数ぴったりで埋まった場合はその行の
    # 最終列に留まる。
    sub _walk_position {
        my ($text, $cols) = @_;
        return (0, 0) if $cols <= 0;
        my $row = 0;
        my $used = 0;  # 現在の行で使用済みのセル数(0..cols)
        for my $ch (split //, $text) {
            my $w = _char_width($ch);
            if ($used + $w > $cols) {
                $row++;
                $used = 0;
            }
            $used += $w;
        }
        my $col = ($used == $cols) ? $cols - 1 : $used;
        # 3つ目の値は「その行で使用済みのセル数」そのもの(行末の空き判定用)
        return ($row, $col, $used);
    }

    # プロンプトを表示しつつ1行を対話的に読み込む。矢印キー・Backspace・
    # (use_historyが真なら)↑↓での履歴呼び出しに対応する。
    # 戻り値: 入力された行(生バイト、改行なし)。Ctrl-DでのEOFはundef。
    sub read_line_interactive {
        my ($prompt, $use_history) = @_;
        $use_history = 1 unless defined $use_history;

        # 回答を待っている間などに押されて溜まっていたキー(矢印キーなど)を
        # 捨ててから入力を受け付ける。捨てないと、それがこの入力欄や
        # [y/N] の確認に流れ込んで、意図しない編集や応答になってしまう
        # (iBook G4で、回答待ちの間に押した↓が後から入力として現れた)。
        eval { require POSIX; POSIX::tcflush(fileno(STDIN), POSIX::TCIFLUSH()); };

        my $orig_stty = `stty -g`;
        chomp $orig_stty;
        my ($term_rows, $term_cols) = _term_size();
        # -opostが無いと、環境によっては出力後処理(特にocrnl)が有効なままで
        # 再描画に使う"\r"が改行として扱われ、行を上書きするはずが毎回新しい
        # 行を作ってしまう(結果、入力するたびにどんどん改行されていく)。
        system('stty', 'raw', '-echo', '-opost');

        # 誤って先読みしてしまったバイトを次のループへ戻すためのプッシュバック
        # キュー。マルチバイト文字の続きだと思って読んだバイトが実際には
        # continuationバイトの形式(10xxxxxx)でなかった場合や、下のCPR問い
        # 合わせが実は本物のキー入力だった場合に使う。read_line_interactive
        # の間ずっと使うので、CPR問い合わせより前にここで定義しておく。
        my @pending;

        # 曖昧幅文字(× → π など)の実際の表示幅を、最初のプロンプトで1回だけ
        # 実測する(_measure_ambiguous_width参照)。下の位置実測より前に行う。
        _measure_ambiguous_width(\@pending);

        # 画面の下の方で入力を続けると、再描画そのものが端末を下にスクロール
        # させてしまい、その時々の「打ちかけの状態」が二度と消せないスクロール
        # バック(過去ログ)に焼き付いてしまう(ANSIの画面クリアは今見えている
        # 範囲にしか効かないため)。カーソルの今の行(このプロンプトが始まる
        # 絶対行)をCPRで問い合わせておき、$redraw内で「今回の内容が画面の
        # 最下段を超えそうだ」と分かった、まさにその時だけ改行を差し込んで
        # 避ける(下記$redraw参照)。短い返事がほとんどの通常利用では改行は
        # 一切入らず、実際に長くなった時だけ必要な分だけ余白ができる。CPRに
        # 対応していない/応答がない環境では$start_rowがundefのままになり、
        # この機能は素通りされる(今までの挙動のまま)。
        #
        # ついでに、同じCPRのやり取りを使って$term_rows/$term_colsも
        # `stty size`頼みではなく実測し直す(_probe_terminal_size参照)。
        # 実測できた場合だけ上書きし、できなければ`stty size`ベースの
        # 値のまま(今までの挙動)にフォールバックする。
        my ($probed_rows, $probed_cols, $start_row) = _probe_terminal_size(\@pending);
        if (defined $probed_rows) {
            _debug_log(sprintf("[probe] using measured size: %dx%d (stty said %dx%d)\n",
                $probed_rows, $probed_cols, $term_rows, $term_cols));
            $term_rows = $probed_rows;
            $term_cols = $probed_cols;
        } else {
            _debug_log(sprintf("[probe] measurement failed, falling back to stty size: %dx%d\n",
                $term_rows, $term_cols));
        }

        my $buf = '';                    # 生バイト列
        my $pos = 0;                     # カーソル位置(バイト単位、常に文字境界)
        my $hist_idx = scalar(@HISTORY); # 履歴カーソル(配列末尾 = 新規入力中)
        my $saved_buf = '';              # 履歴を辿る前の入力を退避しておく

        # $promptの先頭改行(例: "\nご用件をどうぞ> ")は最初の表示でだけ使う。
        # 再描画のたびにこれをそのまま含めて出すと、キー入力するたびに
        # 改行が挿入され続けて新しい行がどんどん増えてしまう。
        (my $redraw_prompt = $prompt) =~ s/^\n+//;

        # redraw_promptだけを表示した状態(bufが空)で何行分の表示になるかを初期値とする。
        my $rows_used = (_walk_position($redraw_prompt, $term_cols))[0] + 1;

        # カーソルが「ブロックの先頭から数えて今何行目にいるか」(0始まり)。
        # 左右矢印でカーソルが行の途中(かつ複数行ある場合は別の行)に来ている
        # ことがあるので、$rows_used(ブロック全体の高さ)とは別に必要になる。
        # 初期状態(buf空)ではカーソルは末尾、つまりredraw_promptの最終行にいる。
        my $cursor_display_row = (_walk_position($redraw_prompt, $term_cols))[0];

        # 行末の「残り1マス以下」対策。実機(iBook G4、Tiger の Terminal.app)
        # で、カーソルが行末の残り1マスにいる状態でことえりの変換を始めると、
        # 全角の変換中文字がそこに収まらず、Terminal.app がそれを過去ログの
        # 最上部(ログインより上)に描き、大量の空行まで作ってしまう不具合が
        # ログで確認された(89桁のウインドウ+40桁のプロンプトで、全角だけを
        # 打つと必ず残り1マスになる)。そこで、カーソルが入力の末尾にあり、
        # その行の残りが1マス以下になったら、カーソルを先に次の行の先頭へ
        # 移しておく。全角文字はどのみち次の行に送られるので表示は変わらず、
        # 半角文字が来た時だけ右端の1マスに戻してから書く(下の追記処理)。
        # $pushed が真の間、カーソルは「ブロックの次の空行の先頭」にいる。
        my $pushed = 0;
        # 押し出した時、元の行に残っていた空きマス数(1 か 0)。0 は行が
        # ちょうど埋まっていた場合で、次の文字は半角でも次の行に書く。
        my $pushed_room = 0;
        my $settle_cursor = sub {
            my ($text_full) = @_;
            my ($r, $c, $used) = _walk_position($text_full, $term_cols);
            return unless $used >= $term_cols - 1;
            print "\r\n";
            $pushed = 1;
            $pushed_room = $term_cols - $used;
            $cursor_display_row = $r + 1;
            $rows_used = $r + 2;
            # 最下段で改行した場合は端末がスクロールしたので、基準行も上へ
            if (defined $start_row && $start_row + $r + 1 > $term_rows) {
                $start_row = $term_rows - ($r + 1);
                $start_row = 1 if $start_row < 1;
            }
            _debug_log(sprintf("[settle] pushed cursor to next row (used=%d), start_row=%s\n",
                $used, defined $start_row ? $start_row : 'undef'));
        };

        my $redraw = sub {
            # 再描画は「前回カーソルがいた行」からブロック先頭まで戻るので、
            # 次の行へ移していた場合もその行数込みで正しく戻れる。
            $pushed = 0;
            # $bufは生バイトのUTF-8。STDOUTには:encoding(UTF-8)層が付いているので
            # 一度Perl文字列にデコードしてから渡さないと二重エンコードで文字化けする。
            my $text   = decode('UTF-8', $buf, FB_DEFAULT);
            my $before = decode('UTF-8', substr($buf, 0, $pos), FB_DEFAULT);
            my $full_text   = $redraw_prompt . $text;
            my $full_width  = _display_width_chars($full_text);
            my $cursor_width = _display_width_chars($redraw_prompt . $before);
            my $end_row = (_walk_position($full_text, $term_cols))[0];

            # デバッグ用: 実際に画面へ送るエスケープシーケンスと、その根拠になった
            # 計算結果をそのまま記録する。CLAUDE_DEBUG_INPUT有効時のみ。
            # 「送った内容」と「実際の画面表示」を突き合わせれば、このコードの
            # 計算ミスなのか、端末側がその命令を正しく解釈できていないのかを
            # 切り分けられる。
            _debug_log(sprintf(
                "[redraw] term_cols=%d pos=%d buf_hex=%s rows_used_before=%d full_width=%d cursor_width=%d end_row=%d\n",
                $term_cols, $pos, unpack('H*', $buf), $rows_used, $full_width, $cursor_width, $end_row
            ));

            # 遅延式の画面末尾よけ: 今回の内容が実際に端末の最下段を超えそうに
            # なった、まさにその瞬間だけ改行を差し込んで避ける(毎回先回りで
            # 予約すると、短い返事がほとんどの通常利用でも無駄な空白行が
            # スクロールバックに残ってしまうため)。$start_row(このプロンプトが
            # 始まった絶対行、CPRで取得済み)が分かっている時だけ判定できる。
            # $start_rowは1始まりの絶対行なので、ブロックの最終行は
            # $start_row + $end_row。これが最下段($term_rows)ちょうどなら
            # まだ収まっている(以前は >= で判定していたため、プロンプトが
            # 最下行から始まると最初のキーで不要な改行を送っていた)。
            if (defined $start_row && $start_row + $end_row > $term_rows) {
                my $overflow = $start_row + $end_row - $term_rows;
                _debug_log(sprintf("[redraw] lazy headroom: send %d newline(s), start_row was %d\n",
                    $overflow, $start_row));
                print "\n" x $overflow, "\r";

                # 改行を送った時、カーソルが画面の本当の最下段にまだ達して
                # いなければ実際にはスクロールが起きず、ただ1行下に動くだけ
                # で終わる。逆に既に最下段にいれば本当にスクロールし、これ
                # までブロックの上にあった全ての内容(このブロック自身も
                # 含む)の行番号が一斉に若くなる。実機のログでこの2つを
                # 「必ずスクロールしたはず」と決め打ちして計算していたのが
                # 原因の不具合が見つかった(スクロールが起きていないのに
                # 基準行を1つずらしてしまい、次の再描画が本来より1行下に
                # ずれて、古い行が消されずに残ったまま新しい行が重なって
                # 見える)。相対移動(CUU)はスクロールの有無に関係なく必ず
                # 正しく効くので、まず改行前の位置関係で「ブロック先頭のはず」
                # の場所までカーソルを戻し、そこでCPRを使って絶対行を直接
                # 測り直す — 推測ではなく実測に置き換えることで、スクロール
                # した・していない両方のケースを区別なく正しく扱える。
                # 戻る量は$cursor_display_rowだけでなく、たった今下に送った
                # 改行の分($overflow)も足す必要がある。改行前にいた位置
                # (ブロック先頭から$cursor_display_row行目)から、改行で
                # さらに$overflow行下に動いているので、ブロック先頭まで
                # 戻るにはその合計ぶん上に戻らないといけない(ここで
                # $overflowを足し忘れて$cursor_display_rowぶんしか戻らず、
                # 結局ブロック先頭より下でCPRを測ってしまい、かえって
                # 症状が悪化するミスが実際にあった)。
                my $back = $cursor_display_row + $overflow;
                if ($back > 0) {
                    print "\x1b[" . $back . "A";
                }
                my $measured = _query_cursor_row(\@pending);
                if (defined $measured) {
                    $start_row = $measured;
                } else {
                    # CPRが効かない環境向けの最終手段: 従来通りの推測
                    $start_row -= $overflow;
                    $start_row = 1 if $start_row < 1;
                }
                _debug_log(sprintf("[redraw] lazy headroom: start_row now %d (measured=%s)\n",
                    $start_row, defined $measured ? $measured : 'undef'));
                # 既にブロック先頭まで戻ってきているので、この下にある
                # 「ブロック先頭まで戻す」処理を二重に行わないよう印を付ける。
                $cursor_display_row = 0;
            }

            # 前回の再描画で「カーソルが実際にいた行」(ブロック先頭から数えて
            # 何行目か)ぶんだけ戻し、そこから前回の表示の行をすべて消す(下記)。
            # 左右矢印で行の途中に戻っていることがあるため、ここは
            # $rows_used(ブロック全体の高さ)ではなく$cursor_display_rowを
            # 使う必要がある — ブロックの高さを使うと、カーソルが先頭寄りの
            # 行にいる時に戻りすぎて、プロンプトより上の会話履歴まで消して
            # しまう(実機のテストで確認したバグ)。最終行だけをクリアする
            # "\r\x1b[K"では前の行が消えずに残って積み重なる、という当初の
            # バグも、ブロックの全行を消す方式で防いでいる。
            if ($cursor_display_row > 0) {
                _debug_log(sprintf("[redraw] send: CUU %d\n", $cursor_display_row));
                print "\x1b[" . $cursor_display_row . "A";
            }

            # 前回の表示(ブロック先頭から$rows_used行)を、1行ずつ EL(行消去)で
            # 消してからブロック先頭へ戻る。以前は ED0(カーソルから画面末尾
            # まで消去)を使っていたが、Tiger の Terminal.app は ED0 を受け取る
            # たびに、消す範囲の行(カーソルの行から画面の一番下まで)を過去ログ
            # に押し出してしまう。←キーや文字入力のたびに数十行の空行と入力の
            # 断片が過去ログに溜まり、スクロールバーがどんどん縮んでいた
            # (iBook G4で保存したスクロールバッファで確認。消去命令だけを
            # 繰り返す比較テストでも、ELでは過去ログが増えずED0では増えた)。
            # CUD(1行下へ)は画面の最下段ではスクロールしないので、ここでも
            # 過去ログは増えない。
            my $clear = "\r\x1b[K";
            for (2 .. $rows_used) {
                $clear .= "\x1b[B\r\x1b[K";
            }
            $clear .= "\x1b[" . ($rows_used - 1) . "A" if $rows_used > 1;
            # カーソルが行の途中にある時は、カーソルより後ろの文字列を
            # 反転表示(SGR 7)にする。実機テスト(PowerBook G4)で、矢印キーで
            # カーソルを動かした後に自分が今どこにいるか見失い、意図しない
            # 位置に文字を挿入してしまう事例が見つかったための対策。端末の
            # 点滅カーソルだけでは古い液晶/CRTでは位置が分かりにくいため、
            # 「ここから先が今のカーソルの後ろです」を文字色の反転で明示する。
            # SGR(反転)は幅を持たない制御コードなので、_walk_position等の
            # 桁計算には一切影響しない。
            #
            # その後、iBook G4で「カーソルより後ろが全部反転すると、選択されて
            # 上書きされるように見えて、どこから入力が始まるのか分かりにくい」
            # という声があったため、反転するのはカーソル位置の1文字だけにした
            # (普通の端末のブロック型カーソルと同じ見え方。打った文字はこの
            # 文字の前に入る)。
            if ($cursor_width < $full_width) {
                my $after = substr($text, length($before));
                my $at   = substr($after, 0, 1);
                my $rest = substr($after, 1);
                _debug_log(sprintf("[redraw] send: clear %d row(s) with EL + text=%s (reverse-video char at cursor)\n",
                    $rows_used, unpack('H*', encode('UTF-8', $full_text))));
                print $clear, $redraw_prompt, $before, "\x1b[7m", $at, "\x1b[0m", $rest;
            } else {
                _debug_log(sprintf("[redraw] send: clear %d row(s) with EL + text=%s\n",
                    $rows_used, unpack('H*', encode('UTF-8', $full_text))));
                print $clear, $full_text;
            }

            $rows_used = $end_row + 1;
            _debug_log(sprintf("[redraw] rows_used_after=%d\n", $rows_used));

            if ($cursor_width < $full_width) {
                my ($cur_row, $cur_col, $cur_used) = _walk_position($redraw_prompt . $before, $term_cols);
                # カーソルの直後の文字がこの行に収まらず次の行へ送られている
                # 場合(全角文字の手前で行末に1マスだけ空きが残っている時や、
                # 行がちょうど埋まっている時)、カーソルは次の行の先頭、つまり
                # その文字の上に置く。以前は行末の空いた1マス(または行の最後の
                # 文字の上)に置いていたため、実機(PowerMac G4、59桁の
                # Terminal.app)でそこからことえりの変換を始めると、全角の
                # 変換中文字が1マスに収まらず、違う位置に入力が始まって見える
                # 不具合になっていた(入力の末尾での同じ問題は$settle_cursorで
                # 対策済みだったが、矢印で途中に戻った場合が抜けていた)。
                my $next_ch = substr($text, length($before), 1);
                if ($cur_used + _char_width($next_ch) > $term_cols) {
                    $cur_row++;
                    $cur_col = 0;
                }
                _debug_log(sprintf("[redraw] cursor not at end: cur_row=%d cur_col=%d\n", $cur_row, $cur_col));
                if ($end_row > $cur_row) {
                    _debug_log(sprintf("[redraw] send: CUU %d\n", $end_row - $cur_row));
                    print "\x1b[" . ($end_row - $cur_row) . "A";
                }
                _debug_log(sprintf("[redraw] send: CHA %d\n", $cur_col + 1));
                print "\x1b[" . ($cur_col + 1) . "G";
                $cursor_display_row = $cur_row;
            } else {
                $cursor_display_row = $end_row;
                $settle_cursor->($full_text);
            }
        };

        print $prompt;
        _debug_log("=== read_line_interactive start ===\n");

        # (プッシュバックキュー@pendingはCPR問い合わせと共有するため、
        # この関数の先頭で既に定義済み)
        my $read_one_byte = sub {
            return shift @pending if @pending;
            my $ch;
            my $n = sysread(STDIN, $ch, 1);
            return (defined $n && $n > 0) ? $ch : undef;
        };
        # Mac OS X Tigerの Terminal.app は、IME(日本語入力など)で確定した
        # テキストを渡す際、各バイトの前に0x16(Ctrl-V。端末で伝統的に
        #「次の1文字をそのまま扱う(LNEXT)」の合図として使われるバイト)を
        # 付けて送ってくることがある。このプログラムはraw modeで自前で
        # 入力を処理しておりLNEXTの解釈をしていないため、何もしないと
        # この合図のバイト自体がゴミとして文字列に混入し、UTF-8が壊れて
        # 文字化けする。ここで0x16を読み飛ばし、次のバイトを本来のデータ
        # として扱う。
        my $last_was_lnext = 0;   # 直前のバイトが 0x16(LNEXT)経由で来たか
        my $read_byte = sub {
            my $ch = $read_one_byte->();
            if (defined $ch && $ch eq "\x16") {
                $ch = $read_one_byte->();
                $last_was_lnext = 1;
                _debug_log(sprintf("  (LNEXT 0x16 skipped, next byte: %s)\n",
                    defined $ch ? sprintf('%02x', ord($ch)) : 'eof'));
            }
            else {
                $last_was_lnext = 0;
            }
            return $ch;
        };

        # 入力中にウインドウの大きさが変わったかを見るための、前回読んだ大きさ。
        my ($ws_rows, $ws_cols) = _winsize_now();

        my $result;
        RAW_LOOP: while (1) {
            my $ch = $read_byte->();
            if (!defined $ch) {
                _debug_log("EOF\n");
                $result = undef;  # EOF (Ctrl-D)
                last RAW_LOOP;
            }

            # 入力の途中でウインドウの幅が変わっていたら、新しい幅で書き直して
            # から、このキーを処理する。以前は幅をプロンプト表示時に1回測る
            # だけだったので、起動後に89桁→59桁に狭めると古い89桁のまま計算
            # し続け、折り返した入力を1行だと思い込んで、←キーのたびに
            # プロンプトの行が1行ずつ増えていく不具合になっていた(iBook G4)。
            # Tiger の Terminal.app は幅を変えても表示済みの行を折り返し直さない
            # (はみ出た分が隠れるだけ)ことを実機で確認したので、入力の先頭行の
            # 位置はそのままで、$cursor_display_row ぶん戻って書き直せばよい。
            # 高さが変わると画面上の絶対行がずれうるので、$start_row は測り直す。
            if (defined $ws_cols) {
                my ($nr, $nc) = _winsize_now();
                if (defined $nc && ($nc != $ws_cols || $nr != $ws_rows)) {
                    _debug_log(sprintf("[resize] %dx%d -> %dx%d\n", $ws_rows, $ws_cols, $nr, $nc));
                    ($ws_rows, $ws_cols) = ($nr, $nc);
                    ($term_rows, $term_cols) = ($nr, $nc);
                    my $now_row = _query_cursor_row(\@pending);
                    $start_row = defined $now_row ? $now_row - $cursor_display_row : undef;
                    $start_row = undef if defined $start_row && $start_row < 1;
                    $redraw->();
                }
            }

            my $b = ord($ch);
            _debug_log(sprintf("byte: %02x (%s)\n", $b, ($b >= 0x20 && $b < 0x7f) ? chr($b) : ''));

            if ($b == 13 || $b == 10) {       # Enter
                # 0x16(LNEXT)にくるまれて届いた改行は、ユーザーが送信の
                # つもりで押したEnterではなく、IME(日本語変換)の確定操作が
                # そのまま端末に流れてきたもの。実機のTerminal.appは確定した
                # テキストを 0x16 付きで1バイトずつ送ってくるため、変換候補を
                # 選んでいる途中に確定すると、その確定Enterが行の送信として
                # 扱われて「勝手に回答が始まる」ことがあった。くるまれて
                # いる改行は送信とみなさず読み飛ばす(この1行プロンプトでは
                # 途中の改行そのものに意味はない)。素のEnter(0x16なし)は
                # 今まで通り送信。
                if ($last_was_lnext) {
                    _debug_log("-> newline via LNEXT: treated as IME-commit, not submit\n");
                    next RAW_LOOP;
                }
                _debug_log(sprintf("-> ENTER, buf hex=%s\n", unpack('H*', $buf)));
                # 矢印でカーソルを行の途中(複数行のうち上の方の行)に戻した
                # まま送信すると、そこから改行して回答が入力の残りの行に
                # 重なってしまう。まず入力ブロックの最終行まで下ろす。
                if ($cursor_display_row < $rows_used - 1) {
                    print "\x1b[" . ($rows_used - 1 - $cursor_display_row) . "B";
                }
                # 次の行へ移し済みなら、既に入力の下の空行にいるので改行は不要
                print $pushed ? "\r" : "\r\n";
                $result = $buf;
                last RAW_LOOP;
            }
            elsif ($b == 3) {                  # Ctrl-C: 行をキャンセルして空行扱い
                print $pushed ? "\r" : "\r\n";
                $result = '';
                last RAW_LOOP;
            }
            elsif ($b == 4) {                  # Ctrl-D: 空行ならEOF
                if ($buf eq '') {
                    $result = undef;
                    last RAW_LOOP;
                }
            }
            elsif ($b == 127 || $b == 8) {      # Backspace
                if ($pos > 0) {
                    my $start = $pos - 1;
                    $start-- while $start > 0 && (ord(substr($buf, $start, 1)) & 0xC0) == 0x80;
                    substr($buf, $start, $pos - $start, '');
                    $pos = $start;
                    $redraw->();
                }
            }
            elsif ($b == 27) {                  # ESC: カーソルキーなど
                my $c2 = $read_byte->();
                next RAW_LOOP unless defined $c2;
                if ($c2 eq '[') {
                    my $c3 = $read_byte->();
                    next RAW_LOOP unless defined $c3;
                    if ($c3 eq 'C') {            # →
                        if ($pos < length($buf)) {
                            $pos += _utf8_char_len(substr($buf, $pos, 1));
                            $redraw->();
                        }
                    }
                    elsif ($c3 eq 'D') {         # ←
                        if ($pos > 0) {
                            my $start = $pos - 1;
                            $start-- while $start > 0 && (ord(substr($buf, $start, 1)) & 0xC0) == 0x80;
                            $pos = $start;
                            $redraw->();
                        }
                    }
                    elsif ($use_history && $c3 eq 'A') {  # ↑ 履歴を遡る
                        if ($hist_idx > 0) {
                            $saved_buf = $buf if $hist_idx == @HISTORY;
                            $hist_idx--;
                            $buf = $HISTORY[$hist_idx];
                            $pos = length($buf);
                            $redraw->();
                        }
                    }
                    elsif ($use_history && $c3 eq 'B') {  # ↓ 履歴を進める
                        if ($hist_idx < @HISTORY) {
                            $hist_idx++;
                            $buf = ($hist_idx == @HISTORY) ? $saved_buf : $HISTORY[$hist_idx];
                            $pos = length($buf);
                            $redraw->();
                        }
                    }
                    elsif ($c3 =~ /[0-9;]/) {
                        # ESC [ <数字やセミコロン...> <終端文字> の形。
                        # 数字/セミコロンを終端文字が来るまで集める。
                        my $params = $c3;
                        my $final;
                        while (1) {
                            my $cx = $read_byte->();
                            last unless defined $cx;
                            if ($cx =~ /[0-9;]/) { $params .= $cx; next; }
                            $final = $cx;
                            last;
                        }
                        if (defined $final && $final eq '~' && $params eq '3') {
                            # Delete キー (ESC [ 3 ~)
                            if ($pos < length($buf)) {
                                substr($buf, $pos, _utf8_char_len(substr($buf, $pos, 1)), '');
                                $redraw->();
                            }
                        }
                        # それ以外(特に $final eq 'R' = カーソル位置応答 CPR の
                        # 紛れ込み)は、まるごと読み捨てる。プロンプトが立て続けに
                        # 始まった時などに、こちらが送った位置問い合わせへの
                        # 端末からの遅れた応答("\x1b[32;59R" など)が入力に
                        # 混ざることがあり、以前はその一部("これ;59R"など)が
                        # そのまま文字として行に入っていた。ここで CSI シーケンス
                        # 全体を消費してしまえば、文字化けせず素通りできる。
                        _debug_log(sprintf("[input] swallowed CSI: ESC [ %s %s\n",
                            $params, defined $final ? $final : '(eof)'));
                    }
                }
            }
            else {                               # 通常の文字(UTF-8の生バイト)
                # マルチバイト文字の途中(バイトが揃っていない状態)でredrawすると
                # decode()が不完全な列を「�」に化けさせてしまうため、1文字分の
                # バイトが揃うまで読んでからバッファに追加・再描画する。
                # ただし、続くバイトが本当にUTF-8のcontinuationバイト(10xxxxxx)
                # でなければ、それは別の文字/キーの先頭バイトなので読み戻す
                # (でないと、本来の入力を誤って飲み込んでしまい、以降の入力が
                # 効かなくなってしまう)。
                my $need = _utf8_char_len($ch) - 1;
                my $char = $ch;
                while ($need > 0) {
                    my $cont = $read_byte->();
                    last unless defined $cont;
                    _debug_log(sprintf("  continuation byte: %02x\n", ord($cont)));
                    if ((ord($cont) & 0xC0) != 0x80) {
                        unshift @pending, $cont;
                        last;
                    }
                    $char .= $cont;
                    $need--;
                }
                substr($buf, $pos, 0) = $char;
                $pos += length($char);

                # 速い経路: カーソルが行末(純粋な追記で、途中への挿入では
                # ない)で、かつ今回の1文字では行の折り返しも画面末尾よけの
                # 改行挿入も起きないと分かっている時は、行全体を消して描き
                # 直すのではなく、その1文字だけをそのまま print する。
                # 毎キーストロークで全再描画すると、遅い実機では入力のたびに
                # 目の前の行が一瞬で総書き換えされてチラつき、どこを読めば
                # いいのか・カーソルがどこかを見失う原因になる(実機の
                # PowerBook G4で報告された)。折り返し・挿入・矢印・履歴・
                # Backspace など、位置がずれる操作の時だけ従来通り $redraw
                # する。
                #
                # 行末への追記なら、折り返しや画面下端でのスクロールが起きる
                # 場合でも全再描画はしない(`cat`と同じく、端末自身の自動
                # 折り返し・スクロールに任せる)。実機(iBook G4のTerminal.app)
                # で、ことえりの確定文字が連続で届いている最中に折り返し用の
                # 全再描画(CR+画面消去+再出力)を挟むと、Terminal.appが変換
                # 中の文字の断片を過去ログのはるか上に書き残し、大きな空白が
                # できる不具合が確認された(`cat`では起きない)。追記だけなら
                # 端末が下端でスクロールしても、上に押し出されるのは確定済みの
                # 内容なので過去ログは汚れない。
                my $fast = 0;
                if ($pos == length($buf)) {
                    my $new_full = $redraw_prompt . decode('UTF-8', $buf, FB_DEFAULT);
                    my ($nr, $nc) = _walk_position($new_full, $term_cols);
                    my $dchar = decode('UTF-8', $char, FB_DEFAULT);
                    if ($pushed) {
                        # カーソルを次の行へ移してあった。全角ならそのまま
                        # (端末の折り返しと同じ位置)。半角は右端の1マスに入る
                        # はずなので、元の行の右端へ戻してから書く。ただし元の行が
                        # ちょうど埋まっていた(空き0)なら戻らない。以前は空きが
                        # 0でも戻っていたため、行末ちょうどで半角を打つと直前の
                        # 文字を上書きして1文字消えたように見えていた。
                        if (_char_width($dchar) == 1 && $pushed_room == 1) {
                            print "\x1b[A\x1b[" . $term_cols . "G";
                        }
                        $pushed = 0;
                    }
                    print $dchar;
                    # ブロック末尾が画面の最下段を超えた分だけ端末がスクロール
                    # したので、ブロック先頭の絶対行もその分だけ上にずれる。
                    if (defined $start_row && $start_row + $nr > $term_rows) {
                        $start_row = $term_rows - $nr;
                        $start_row = 1 if $start_row < 1;
                    }
                    $cursor_display_row = $nr;
                    $rows_used = $nr + 1;
                    _debug_log(sprintf("[fast] append 1 char, pos=%d nr=%d nc=%d start_row=%s\n",
                        $pos, $nr, $nc, defined $start_row ? $start_row : 'undef'));
                    $settle_cursor->($new_full);
                    $fast = 1;
                }
                $redraw->() unless $fast;
            }
        }

        system('stty', $orig_stty) if defined $orig_stty && $orig_stty ne '';

        if ($use_history && defined $result && $result ne '') {
            push @HISTORY, $result;
        }
        return $result;
    }
}

sub run_tool {
    my ($name, $input) = @_;

    # run_toolの戻り値はユーザーに直接表示されるのではなく、モデルへの
    # tool_resultとして送り返される内容(=モデルが読むログ)。人間が直接
    # 目にするのはconfirm()の確認プロンプトの方なので、そちらだけ日英
    # 併記にし、こちらは英語で統一する(システムプロンプトで、返信は
    # ユーザーの言語に合わせるよう既に指示してある)。
    if ($name eq 'read_file') {
        my $path = $input->{path};
        open(my $fh, '<:encoding(UTF-8)', $path) or return "Error: cannot open $path: $!";
        local $/;
        my $content = <$fh>;
        close $fh;
        return $content;
    }
    elsif ($name eq 'write_file') {
        my $path = $input->{path};
        unless (confirm("Write to file '$path'? / ファイル '$path' に書き込みます")) {
            return "Cancelled by user.";
        }
        open(my $fh, '>:encoding(UTF-8)', $path) or return "Error: cannot write $path: $!";
        print $fh $input->{content};
        close $fh;
        return "Write complete: $path";
    }
    elsif ($name eq 'list_dir') {
        my $path = $input->{path} || '.';
        opendir(my $dh, $path) or return "Error: cannot open $path: $!";
        my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
        closedir $dh;
        return join("\n", @entries);
    }
    elsif ($name eq 'run_shell') {
        my $command = $input->{command};
        unless (confirm("Run this command: $command / コマンドを実行します: $command")) {
            return "Cancelled by user.";
        }
        my $output = `$command 2>&1`;
        return $output eq '' ? '(no output)' : $output;
    }
    else {
        return "Unknown tool: $name";
    }
}

# ------------------------------------------------------------------
# 会話ループ
# ------------------------------------------------------------------
my @messages;

# 入力欄(read_line_interactive)の外、つまり回答を待っている間や表示して
# いる間は、端末のエコーを切っておく。切らないと、その間に押した矢印キー
# が "^[[B" のような文字として回答の途中に表示されてしまう(iBook G4で
# 確認)。押されたキーそのものは入力欄を出す直前に捨てる(上の tcflush)。
# 終了時・Ctrl-Cなどで止めた時は、必ず元の端末設定に戻す。戻さないと、
# advisor を抜けた後のシェルで打った文字が見えなくなる。
my $SAVED_STTY;
if (-t STDIN) {
    $SAVED_STTY = `stty -g 2>/dev/null`;
    $SAVED_STTY =~ s/\s+\z//;
    if ($SAVED_STTY ne '') {
        system('stty', '-echo');
        for my $sig (qw(INT TERM HUP)) {
            $SIG{$sig} = sub { print "\n"; exit 130 };   # exit で下の END が走る
        }
    }
}
END {
    system('stty', $SAVED_STTY) if defined $SAVED_STTY && $SAVED_STTY ne '';
}

print "=== iBook G4 Advisor ===\n";
{
    my $where = '';
    if ($PROVIDER eq 'openai' && $API_URL =~ m{^https?://([^/]+)}) {
        $where = " @ $1";
    }
    print "[$PROVIDER / $MODEL$where]\n";
}
print "Hello. (Type 'exit' or Ctrl-D to quit. Switch AI with /claude /gemini /openai)\n";
print "こんにちは。(終了は 'exit' または Ctrl-D。AI切り替えは /claude /gemini /openai)\n";

while (1) {
    my $input = read_line_interactive("\nWhat can I help with? / ご用件をどうぞ> ");
    last unless defined $input;
    # 行全体(生バイト)が揃ってから、まとめてUTF-8デコードする
    $input = decode('UTF-8', $input, FB_DEFAULT);
    next if $input eq '';
    last if $input eq 'exit';

    if ($input eq '/claude' || $input eq '/gemini' || $input eq '/openai') {
        my $target = $input eq '/claude' ? 'anthropic'
                   : $input eq '/gemini' ? 'gemini'
                   :                       'openai';
        if ($target eq $PROVIDER) {
            print "\nAlready on [$PROVIDER / $MODEL]. / すでに [$PROVIDER / $MODEL] です。\n";
        }
        elsif ($target eq 'openai' && !$ENV{OPENAI_BASE_URL}) {
            # openaiは「キー」ではなく接続先URLが要る。その場で対話的に
            # 入れてもらうより、環境変数を設定して起動し直す方が確実。
            print "\nSwitching to an OpenAI-compatible server needs OPENAI_BASE_URL set.\n";
            print "e.g. export OPENAI_BASE_URL=http://192.168.1.50:8080/v1\n";
            print "(also OPENAI_API_KEY and CLAUDE_MODEL if needed)\n";
            print "Set it and restart. Staying on [$PROVIDER / $MODEL] for now.\n";
            print "OpenAI互換サーバーへの切り替えには OPENAI_BASE_URL の設定が必要です。\n";
            print "例: export OPENAI_BASE_URL=http://192.168.1.50:8080/v1\n";
            print "(必要なら OPENAI_API_KEY と CLAUDE_MODEL も)\n";
            print "設定してから起動し直してください。[$PROVIDER / $MODEL] のまま続けます。\n";
        }
        else {
            eval { configure_provider($target) };
            if ($@ && $target eq 'openai') {
                print "\nCould not switch: $@";
            }
            elsif ($@) {
                # キーが無くて切り替えられない場合、その場で入力してもらう。
                # EscかCtrl+Cでキャンセルすれば今までどおり元のプロバイダのまま続けられる。
                my $key_name = $target eq 'gemini' ? 'GEMINI_API_KEY' : 'ANTHROPIC_API_KEY';
                my $key = read_secret_or_cancel(
                    "\n$key_name is not set yet. Please enter it (Esc or Ctrl+C to cancel)\n"
                  . "$key_name がまだ設定されていません。入力してください(Escまたは Ctrl+Cでキャンセル)\n> ");
                if (!defined $key || $key eq '') {
                    print "\nCancelled. Staying on [$PROVIDER / $MODEL]. / キャンセルしました。[$PROVIDER / $MODEL] のままです。\n";
                }
                else {
                    $ENV{$key_name} = $key;
                    eval { configure_provider($target) };
                    if ($@) {
                        print "\nStill could not switch: $@";
                    }
                    else {
                        print "\nSwitched to [$PROVIDER / $MODEL]. The conversation so far carries over.\n";
                        print "[$PROVIDER / $MODEL] に切り替えました。ここまでの会話はそのまま引き継がれます。\n";
                        if (confirm("Save this key to $ENV_FILE_PATH so you don't need to enter it again? / このキーを $ENV_FILE_PATH に保存して、次回から入力せずに使えるようにしますか")) {
                            if (open(my $ef, '>>', $ENV_FILE_PATH)) {
                                print $ef "export $key_name=$key\n";
                                close $ef;
                                chmod 0600, $ENV_FILE_PATH;
                                print "Saved. / 保存しました。\n";
                            }
                            else {
                                print "Could not save (cannot write $ENV_FILE_PATH). / 保存に失敗しました($ENV_FILE_PATH に書き込めません)。\n";
                            }
                        }
                    }
                }
            }
            else {
                print "\nSwitched to [$PROVIDER / $MODEL]. The conversation so far carries over.\n";
                print "[$PROVIDER / $MODEL] に切り替えました。ここまでの会話はそのまま引き継がれます。\n";
            }
        }
        next;
    }

    push @messages, { role => 'user', content => $input };

    while (1) {
        my $body = build_request(\@messages, \@TOOLS, system_prompt_for_current_provider());
        my $resp = call_api($API_URL, build_headers(), MiniJSON::encode($body));

        my @content_blocks = eval { parse_response($resp) };
        if ($@) {
            print $@;
            last;
        }
        push @messages, { role => 'assistant', content => \@content_blocks };

        my @tool_results;
        for my $block (@content_blocks) {
            if ($block->{type} eq 'text') {
                print "\n" . reply_label() . "> ";
                slow_print("$block->{text}\n");
            }
            elsif ($block->{type} eq 'tool_use') {
                print "\n[tool_use] $block->{name}(" . MiniJSON::encode($block->{input}) . ")\n";
                my $result = run_tool($block->{name}, $block->{input});
                push @tool_results, {
                    type => 'tool_result',
                    tool_use_id => $block->{id},
                    name => $block->{name},
                    content => $result,
                };
            }
        }

        if (@tool_results) {
            push @messages, { role => 'user', content => \@tool_results };
            next; # ツール結果を送ってもう一度APIを呼ぶ
        }

        last; # tool_useが無ければこのターンは終了
    }
}

print "\nGoodbye. / さようなら。\n";
