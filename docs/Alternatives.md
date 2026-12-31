# OSの制約と代わりに使える機能

iPadOS 17以降の通常のアプリでできることをまとめました。各表の右欄には、端末やOSによる制限と、データの共有範囲を守るためにMusePadで設けた制限を記載しています。iPhoneを使う項目では両端末に同じ版をインストールし、[登録と照合](Phone.md#登録と停止)を済ませてください。ロックや画面の切り替えで通信が途切れることがあります。

## 電話をかけるとき

| やりたいこと | MusePadでの操作 | 残る制約 |
| --- | --- | --- |
| 発信に使う端末を選ぶ | [番号を確認](Phone.md#電話や連絡先の範囲)し、iPadか、対応する登録済みiPhoneの発信画面を選びます。iPhoneを使うときは両端末で確認します。 | 通話アプリと回線はシステムが選びます。発信画面が開いても実際に発信できたかは分かりません。 |
| 連絡先から番号を探す | iPadで本人が選択し、共有を許可した範囲を検索できます。iPhoneだけにある番号は本人が補助アプリで1件選びます。 | iPhoneの電話帳全体を検索したり、番号を自動で転送したりすることはできません。 |
| 着信や通話に合わせて部屋を静かにする | iPadで観測できる通話を優先します。iPhone側だけの通話には、[接続ごとの音声停止](Phone.md#iphoneで電話中に部屋を静かにする)を両端で許可します。 | 短い着信や全画面の着信は見逃すことがあります。確実にマイクを止めたいときは先にアプリのマイクをロックします。 |
| 通話中に別の着信に気づく | 両端末で音声停止と[件数の表示](Phone.md#iphoneの着信と通話中の件数を分けて見る)を別々に許可します。通話中と着信中を分けて確認できます。 | 同じ件数のままの入れ替わりや、観測できなかった短い着信は区別できません。 |
| 通話を切り替える、消音する、切る | iPadには確認できた状態を表示します。カードを閉じた後も電話は続きます。 | 電話機で対象の通話を選び、応答、拒否、保留、消音、出力先の変更や終話を行います。相手の氏名や、不在と拒否の区別は推測しません。 |
| 最近の通話を振り返る | 保存を許可すると、iPadで確認できた[通話状態の履歴](Privacy.md#iphoneの在席確認と履歴)が残ります。Museが読むには別の許可が必要です。 | 電話機の通話履歴全体にはアクセスできません。iPhoneから音声停止のために受け取る状態や、一時表示する件数は履歴に残りません。 |

**緊急時は電話機の緊急通報を直接使ってください。** 一度送った番号やシステムへの引き継ぎは取り消せない場合があります。結果が不明なときは、電話機の画面で確認してから次の操作に進みます。

## 相談と記録

| やりたいこと | 使える方法 | 残る制約 |
| --- | --- | --- |
| 電話中の相談内容を残す | iPadで接続中の通話を特定できるときに[通話メモを手入力](Phone.md#通話後に文字で相談する)します。終話後に本人確認を行い、宛先と全文を見直して自分で送ります。 | 双方向の通話音声を隔離できないため、電話中の音声相談はできません。入力は一時的です。送信先の履歴や以後の応答に内容が残る場合があります。 |
| 通話の記録を提出する | 参加者全員の許可を得た[既存の音声ファイル](Conversation.md#許可済みの通話記録を提出する)を選びます。Ogg Opusのほか、対応するM4AとWAVをiPad内で変換・分割できます。 | 同意の有無や記録の完全性はファイルから判定できません。録音や原本の管理は記録を作ったアプリで行います。 |
| 通知の一部だけを部屋に出す | iPhoneで[写真の文字や文章からメモを作成](Phone.md#ipadにメモを出す)し、必要な行を選びます。読み間違いや第三者の情報を確認して送ります。 | 他のアプリの通知履歴やアイコンは取得しません。短い切断後に送信を試みるのも本人が予約したメモだけです。 |

接続先からのシステム通話の強制終了、録音、録音削除、自動録音設定の4操作は引き続き受け付けません。利用者が行うファイルの選択と送信は別の操作です。[操作別の範囲](Capabilities.md)も確認してください。

## 部屋と音楽

| やりたいこと | 使える方法 | 残る制約 |
| --- | --- | --- |
| 部屋の照度を知る | 明るさを知りたい場所に[対応するBluetooth LE照度計](Phone.md#外部照度センサーを使う)を置き、試しに測ってから登録します。 | iPadの内蔵環境光センサーの値は読みません。照度計で測れないときは不明です。画面輝度は別に扱います。 |
| iPhoneが近いときだけ案内を受ける | [在席確認と電波の強さ](Phone.md#明るさと近さ)を使います。 | 正確な距離、在室や持ち主の身元を保証しません。照度や電波だけで設定を解除しません。 |
| 会話中に音楽を小さくする | [MusePad内で再生する曲を選択](Conversation.md#音楽と音声操作)し、端末内の対応曲を使います。会話中は曲の再生レベルを約20 dB下げ、終了時は最後に選んだ音量を使います。 | 保護された音源、クラウドにしかない曲、他アプリの減音幅には適用できません。実際の聞こえ方は音源と出力先にも左右されます。 |
| iPad全体の音量や再生元を変える | 本体ボタンや設定のシステム音量スライダを自分で操作します。MusePadが把握する曲順にはアプリの再生操作を使えます。 | 接続先が調整できるのはアプリの音量です。他アプリの任意の曲順は取得できず、iPadをiPhoneの汎用Bluetoothスピーカーにすることもできません。 |
| アプリを閉じている間に予定を知る | [通知](Room.md#部屋を離れている間に通知を受け取る)でタイマーの終了やウィジェットの準備を知り、部屋を開きます。 | 背面での準備・通信や定刻の通知到着は保証できません。集中モード、通知設定や端末の状態にも左右されます。 |
| ウィジェットを新しい情報に更新する | [許可した接続先](Privacy.md#ウィジェットの通信)から少量の公開データをHTTPSで取得するか、Museに[更新を予約](Room.md#ウィジェットの更新予約)します。 | 許可した範囲でだけ通信するため、ウィジェットではログイン、リダイレクト、WebSocketによる常時接続を使えません。 |
| 手を使わずにアプリへ戻る | [SiriでMusePadを開く](Room.md#siriやショートカットから戻る)か、ショートカットからタイマーや更新画面の入口を呼び出します。 | 背面で独自の合言葉を聞き続けません。前面に戻ると、以前から許可済みの待ち受けは条件を満たした場合に再開できます。 |
| 端末内の音声認識が使えないときに話しかける | マイクと接続が使えるときは中央のキャラクターに触れて話します。[言語と認識方式](Setup.md#表示と音声認識の言語)を確認し、マイクを使わない場合は会話パネルに文字を入力します。 | 端末内で認識できる言語は機種や設定に依存します。待ち受けを自動でオンライン認識に切り替えません。 |
| 毎日更新を確認する | 毎日の確認通知を、現地時間の正時に設定できます。通知を開き、[バージョンと更新](Setup.md#バージョンを確認する)へ進みます。 | 通知は確認のきっかけです。アプリが決まった時刻に自分を更新することはできません。実際の更新は配布元の手順に従います。 |
| 部屋を表示したままにする | [部屋の表示を維持](Room.md#時計として置いておく)し、必要に応じて[アクセスガイド](Room.md#共用のipadで使う)を本人が開始します。 | 電源投入時の自動起動やホームの置き換えはできません。管理対象のシングルAppモードは管理者が設定・解除します。 |
| 動く背景を読み込む | 制作したアプリから[パノラマ用のH.264 MP4を書き出して読み込む](Room.md#パノラマの読み込み)か、昼夜の静止画を選びます。 | WebMは直接使えません。動作の見本には、実際に動きのある対応動画が必要です。 |

## 採用条件を確認した公開仕様

- **通話**　[通話の状態を観測できる範囲](https://developer.apple.com/documentation/callkit/cxcallobserver)、[連絡先の選択画面](https://developer.apple.com/documentation/contactsui/cncontactpickerviewcontroller)。[既定のダイヤラー](https://developer.apple.com/documentation/livecommunicationkit/preparing-your-app-to-be-the-default-dialer-app)には専用の権限や地域条件があり、この配布では利用しません。
- **通知と写真**　[通知センター](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter)で読めるのは自分のアプリの通知です。[アクセサリへの転送](https://developer.apple.com/documentation/accessorynotifications)には対応機器と地域などの条件があります。ここでは[写真の選択](https://developer.apple.com/documentation/photosui/photospicker)と[端末内の文字認識](https://developer.apple.com/documentation/vision/vnrecognizetextrequest)を使います。
- **明るさ**　[SensorKitの利用条件](https://developer.apple.com/documentation/sensorkit/configuring-your-project-for-sensor-reading)には研究の承認が必要です。外部照度計には[Core Bluetooth](https://developer.apple.com/documentation/corebluetooth/cbcentralmanager)と[Bluetooth SIGの割当番号](https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/Assigned_Numbers/out/en/index-en.html)のIlluminanceを使います。
- **音声**　[音声形式の変換](https://developer.apple.com/documentation/avfaudio/avaudioconverter)、[再生音量](https://developer.apple.com/documentation/avfoundation/avplayer/volume)、[他アプリの一時減音](https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions-swift.struct/duckothers)、[システム音量の手動操作](https://developer.apple.com/documentation/mediaplayer/mpvolumeview)の範囲に従います。
- **時刻と画面復帰**　[バックグラウンド処理の開始時刻](https://developer.apple.com/documentation/backgroundtasks/bgtaskrequest/earliestbegindate)は最も早い実行時刻です。[カレンダー通知](https://developer.apple.com/documentation/usernotifications/uncalendarnotificationtrigger)、[ショートカットの認証](https://developer.apple.com/documentation/appintents/intentauthenticationpolicy/requireslocaldeviceauthentication)、[アクセスガイドの状態](https://developer.apple.com/documentation/uikit/uiaccessibility/isguidedaccessenabled)も参照してください。

各項目の検証範囲は[基本の確認記録](Verification.md)と[追加の確認記録](Checkpoints.md)にあります。シミュレータの結果と、Bluetooth、実際の着信・音量・通知・音声認識などの[実機確認](DeviceChecks.md)は区別しています。
