using System;
using System.Collections;
using System.Collections.Generic;
using UnityEngine;
using UnityEngine.UI;
using UnityEngine.TextCore.LowLevel;
using TMPro;
using UnityEngine.InputSystem;

/// <summary>
/// ライムの吹き出し（Windows デスクトップマスコット用）。
///
/// RAiMCharacterController から text_chunk / bubble_break / chat_end / error を
/// 受け取り、届いた順に追記していく。サーバー側が 140〜270ms 間隔で送ってくるので、
/// 自前でウェイトを入れなくても自然なタイプライター表示になる。
///
/// 箱のサイズは uGUI の VerticalLayoutGroup + ContentSizeFitter に任せる。
/// 幅は固定、高さだけ本文に追従する。必要なコンポーネントは Awake で
/// 自動的に付けるので、Inspector 側の準備は不要。
///
/// 置き方:
///   WindowsOverlay (無効。Windowsビルド時のみ有効化)
///     └ SpeechBubbleCanvas   ← Canvas (Screen Space - Overlay)
///          └ Bubble          ← Image + CanvasGroup + このスクリプト
///               └ Text       ← TextMeshProUGUI
/// </summary>
[RequireComponent(typeof(CanvasGroup))]
public class SpeechBubbleController : MonoBehaviour
{
    [Header("参照")]
    [Tooltip("吹き出し本文の TextMeshProUGUI")]
    [SerializeField] private TextMeshProUGUI label;

    [Tooltip("吹き出しの追従先。ライムの Transform を指定する")]
    [SerializeField] private Transform anchorTarget;
    private RAiM.Presentation.AvatarPresentation avatarPresentation;
    public void BindAvatar(RAiM.Presentation.AvatarPresentation target) { avatarPresentation = target; }

    [Tooltip("しっぽ（三角）の Image。左右反転させる場合に指定。未設定でも動く")]
    [SerializeField] private RectTransform tail;

    [Header("レイアウト")]
    [Tooltip("吹き出しの幅(px)")]
    [SerializeField] private float bubbleWidth = 280f;

    [Tooltip("吹き出しの高さの上限(px)。超えたぶんは古い行から削る")]
    [SerializeField] private float maxBubbleHeight = 240f;

    [Tooltip("箱の内側の余白(px)")]
    [SerializeField] private float padding = 16f;

    [Tooltip("ライムの中心からのオフセット(px)。x は右に出すときの距離")]
    [SerializeField] private Vector2 offset = new Vector2(150f, 180f);

    [Header("表示時間")]
    [Tooltip("chat_end からの基本表示秒数")]
    [SerializeField] private float baseDuration = 4f;

    [Tooltip("1文字あたりの追加秒数")]
    [SerializeField] private float secondsPerChar = 0.15f;

    [Tooltip("表示秒数の下限 / 上限")]
    [SerializeField] private float minDuration = 5f;
    [SerializeField] private float maxDuration = 20f;

    [Tooltip("カーソルが乗っていてもこの秒数を超えたら消す。無限に残るのを防ぐ保険")]
    [SerializeField] private float pointerHoldLimit = 15f;

    [Tooltip("最後に文字が変わってからこの秒数たったら、chat_end が来ていなくても消す。" +
             "chat_end が届かなかったときに吹き出しが残り続けるのを防ぐ保険")]
    [SerializeField] private float staleHideSeconds = 30f;

    [Header("フェード")]
    [SerializeField] private float fadeInSeconds = 0.15f;
    [SerializeField] private float fadeOutSeconds = 0.4f;

    // ------------------------------------------------------------
    // 見た目（2026-12-04、スマホアプリの AB2b にそろえる）
    //
    // 色・角の丸み・フォントはここで決めて、起動時にスクリプトから当てる。
    // シーン（SampleScene）の Image / TextMeshPro の設定は触らない。
    // ------------------------------------------------------------

    /// ライム色の吹き出し。スマホの RaimColors.lime と同じ
    private static readonly Color BubbleLime = new Color32(0xB4, 0xE6, 0x1D, 0xFF);

    /// ライム色の上の文字（考え中の点も同じ色）。RaimColors.onLime
    private static readonly Color BubbleOnLime = new Color32(0x10, 0x14, 0x0A, 0xFF);

    /// エラーの吹き出しの地と文字。RaimColors.panel / text
    private static readonly Color ErrorPanel = new Color32(0x12, 0x18, 0x20, 0xFF);
    private static readonly Color ErrorText = new Color32(0xF4, 0xF8, 0xEA, 0xFF);

    /// 角の丸み(px)と、ライム側の角だけ小さくする丸み(px)。スマホの吹き出しと同じ 20 / 6
    private const int CornerRadius = 20;
    private const int TailCornerRadius = 6;

    /// 丸ゴシック（Zen Maru Gothic、SIL Open Font License 1.1）。
    /// Assets/Resources/Fonts に置いた TTF を起動時に読み、TextMeshPro の動的フォントにする
    private const string FontResourcePath = "Fonts/ZenMaruGothic-Medium";

    /// 一度作ったフォントは使い回す（吹き出しが複数あっても1回だけ作る）
    private static TMP_FontAsset runtimeFont;
    private static bool runtimeFontTried;

    private Image background;

    /// 右に出す時（左下の角が小さい）と、左に出す時（右下の角が小さい）の形
    private Sprite shapeRight;
    private Sprite shapeLeft;

    /// エラーの見た目にしているか
    private bool errorStyle;

    // ------------------------------------------------------------
    // 内部状態
    // ------------------------------------------------------------

    private CanvasGroup canvasGroup;
    private RectTransform rectTransform;

    /// 吹き出しを描く Canvas と、その大きさを決める CanvasScaler（ライムの大きさに合わせるため）
    private Canvas rootCanvas;
    private CanvasScaler canvasScaler;
    private ContentSizeFitter fitter;
    private LayoutElement layoutElement;

    /// 次の text_chunk で新しい吹き出しを始めるかどうか（bubble_break 用）
    private bool startNewBubble = true;

    /// 現在の本文
    private string currentText = "";

    /// 消去タイマーのコルーチン
    private Coroutine hideRoutine;

    /// フェードのコルーチン
    private Coroutine fadeRoutine;

    /// 右に出しているか（false なら左に反転中）
    private bool showingOnRight = true;

    /// 考え中の点を動かしているか
    private bool thinking = false;

    /// 考え中の点を動かすコルーチン
    private Coroutine thinkingRoutine;

    /// 最後に本文を変えた時刻（Time.realtimeSinceStartup）。staleHideSeconds の保険に使う
    private float lastTextTime;

    /// 消去タイマーを始めた時刻（Time.realtimeSinceStartup）。タイマーが止まったときの保険に使う
    private float hideStartTime;

    private void Awake()
    {
        canvasGroup = GetComponent<CanvasGroup>();
        rectTransform = GetComponent<RectTransform>();

        var canvas = GetComponentInParent<Canvas>();
        if (canvas != null)
        {
            rootCanvas = canvas.rootCanvas;
            canvasScaler = rootCanvas.GetComponent<CanvasScaler>();
        }

        if (label == null)
        {
            label = GetComponentInChildren<TextMeshProUGUI>();
        }

        SetupLayout();
        SetupLook();

        // 起動時は隠しておく
        canvasGroup.alpha = 0f;
        canvasGroup.blocksRaycasts = false;
    }

    /// <summary>
    /// 箱のレイアウトを組み立てる。
    ///
    /// 手計算だと本文の状態によってズレるので、幅の固定と高さの追従は
    /// uGUI の仕組みに任せる。必要なコンポーネントはここで自動追加するため、
    /// Inspector で Layout 系を触る必要はない。
    /// </summary>
    private void SetupLayout()
    {
        rectTransform.anchorMin = new Vector2(0.5f, 0.5f);
        rectTransform.anchorMax = new Vector2(0.5f, 0.5f);
        rectTransform.pivot = new Vector2(0.5f, 0.5f);

        // 縦に積むレイアウト。padding が箱の内側の余白になる。
        var group = GetComponent<VerticalLayoutGroup>();
        if (group == null) group = gameObject.AddComponent<VerticalLayoutGroup>();

        int pad = Mathf.RoundToInt(padding);
        group.padding = new RectOffset(pad, pad, pad, pad);
        group.childControlWidth = true;
        group.childControlHeight = true;
        group.childForceExpandWidth = true;
        group.childForceExpandHeight = false;

        // 高さだけ本文に追従させる。幅は sizeDelta の値を保つ。
        fitter = GetComponent<ContentSizeFitter>();
        if (fitter == null) fitter = gameObject.AddComponent<ContentSizeFitter>();

        fitter.horizontalFit = ContentSizeFitter.FitMode.Unconstrained;
        fitter.verticalFit = ContentSizeFitter.FitMode.PreferredSize;

        rectTransform.sizeDelta = new Vector2(bubbleWidth, rectTransform.sizeDelta.y);

        if (label == null) return;

        // 本文は折り返しあり・切り詰めなし。
        // 高さは LayoutGroup が preferredHeight を見て決めてくれる。
        label.enableWordWrapping = true;
        label.overflowMode = TextOverflowModes.Overflow;
        label.alignment = TextAlignmentOptions.TopLeft;

        layoutElement = label.GetComponent<LayoutElement>();
        if (layoutElement == null)
        {
            layoutElement = label.gameObject.AddComponent<LayoutElement>();
        }
    }

    /// <summary>
    /// 色・形・フォントを当てる。失敗しても吹き出しは今までの見た目で出る。
    /// </summary>
    private void SetupLook()
    {
        background = GetComponent<Image>();
        if (background != null)
        {
            try
            {
                shapeRight = CreateBubbleShape(tailOnLeft: true);
                shapeLeft = CreateBubbleShape(tailOnLeft: false);
                background.sprite = showingOnRight ? shapeRight : shapeLeft;
                background.type = Image.Type.Sliced;
                background.pixelsPerUnitMultiplier = 1f;
            }
            catch (Exception e)
            {
                // 作れなければ、シーンの四角い形のまま使う
                Debug.LogWarning($"[Bubble] 吹き出しの形を作れませんでした: {e.Message}");
            }
        }

        if (label != null)
        {
            var font = LoadRuntimeFont(label.font);
            if (font != null) label.font = font;
        }

        ApplyStyle(error: false);
    }

    /// <summary>
    /// ふつうの吹き出し（ライム色に黒い文字）か、エラーの吹き出し（紺に白い文字）にする。
    /// </summary>
    private void ApplyStyle(bool error)
    {
        errorStyle = error;
        if (background != null) background.color = error ? ErrorPanel : BubbleLime;
        if (label != null) label.color = error ? ErrorText : BubbleOnLime;
    }

    /// <summary>
    /// Zen Maru Gothic を読んで、TextMeshPro の動的フォントを作る。
    /// 読めない・作れない時は null を返し、シーンのフォント（M PLUS Rounded 1c）のまま使う。
    /// 作れた時も、足りない字はシーンのフォントで出るよう fallback に入れておく。
    /// </summary>
    private static TMP_FontAsset LoadRuntimeFont(TMP_FontAsset sceneFont)
    {
        if (runtimeFontTried) return runtimeFont;
        runtimeFontTried = true;

        try
        {
            var source = Resources.Load<Font>(FontResourcePath);
            if (source == null)
            {
                Debug.LogWarning($"[Bubble] フォント {FontResourcePath} が見つからないので、元のフォントを使います");
                return null;
            }

            // 18px の本文には 48px で作れば十分きれい。字は使った分だけ足していく（Dynamic）。
            // 日本語は字の数が多いので、atlas がいっぱいになったら次の atlas を足す
            var asset = TMP_FontAsset.CreateFontAsset(
                source, 48, 5, GlyphRenderMode.SDFAA, 1024, 1024,
                AtlasPopulationMode.Dynamic, true);
            if (asset == null)
            {
                Debug.LogWarning("[Bubble] フォントを作れなかったので、元のフォントを使います");
                return null;
            }

            asset.name = "ZenMaruGothic-Medium (runtime)";
            if (sceneFont != null)
            {
                asset.fallbackFontAssetTable = new List<TMP_FontAsset> { sceneFont };
            }
            runtimeFont = asset;
        }
        catch (Exception e)
        {
            Debug.LogWarning($"[Bubble] フォントを読めなかったので、元のフォントを使います: {e.Message}");
            runtimeFont = null;
        }
        return runtimeFont;
    }

    /// <summary>
    /// 角の丸い吹き出しの形を作る。ライムに近い下の角だけ丸みを小さくして、
    /// しっぽの代わりにする（スマホの吹き出しと同じ形）。
    /// 9スライスにするので、箱の大きさが変わっても角の丸みは変わらない。
    /// </summary>
    private static Sprite CreateBubbleShape(bool tailOnLeft)
    {
        int r = CornerRadius;
        int size = r * 2 + 2;
        var tex = new Texture2D(size, size, TextureFormat.RGBA32, false)
        {
            wrapMode = TextureWrapMode.Clamp,
            filterMode = FilterMode.Bilinear,
            name = tailOnLeft ? "BubbleShapeRight" : "BubbleShapeLeft",
        };

        var pixels = new Color32[size * size];
        for (int y = 0; y < size; y++)
        {
            for (int x = 0; x < size; x++)
            {
                // この画素がどの角にいるか（y = 0 が下）
                bool left = x < size / 2;
                bool bottom = y < size / 2;
                int radius = r;
                if (bottom && left == tailOnLeft) radius = TailCornerRadius;

                // 角の円の中心からの距離で、縁をなめらかにする
                float cx = left ? radius : size - radius;
                float cy = bottom ? radius : size - radius;
                float px = x + 0.5f;
                float py = y + 0.5f;
                bool inCorner = (left ? px < cx : px > cx) && (bottom ? py < cy : py > cy);
                float alpha = 1f;
                if (inCorner)
                {
                    float d = Mathf.Sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
                    alpha = Mathf.Clamp01(radius - d + 0.5f);
                }
                pixels[y * size + x] = new Color32(255, 255, 255, (byte)Mathf.RoundToInt(alpha * 255f));
            }
        }
        tex.SetPixels32(pixels);
        tex.Apply(false, true);

        // 色は Image.color で付けるので、形は白で作る
        return Sprite.Create(
            tex,
            new Rect(0, 0, size, size),
            new Vector2(0.5f, 0.5f),
            100f,
            0,
            SpriteMeshType.FullRect,
            new Vector4(r, r, r, r));
    }

    private void LateUpdate()
    {
        if (canvasGroup.alpha <= 0f) return;
        HideIfStale();
        UpdatePosition();
    }

    /// <summary>
    /// 文字が出たまま、消去タイマーも動いていない状態が続いたら消す。
    ///
    /// 以前は chat_end が来ない限り吹き出しが消えなかった。
    /// chat_end が届かない（接続が切れた瞬間に送られた、会話を切り替えて捨てられた など）、
    /// または chat_end の後に文字が届いてタイマーが止まると、吹き出しがずっと残っていた。
    /// 考え中の点は本文ではないので数えない（返事を待っている間は消さない）。
    /// </summary>
    private void HideIfStale()
    {
        if (thinking) return;
        if (string.IsNullOrEmpty(currentText)) return;
        float now = Time.realtimeSinceStartup;

        if (hideRoutine != null)
        {
            // 消去タイマーは動いているはずなのに、上限を過ぎても消えていない。
            // コルーチンが例外で止まると hideRoutine が残ったままになり、
            // 上の保険も効かずに吹き出しがずっと残る。
            float limit = maxDuration + pointerHoldLimit + fadeOutSeconds + 5f;
            if (now - hideStartTime < limit) return;
            Debug.LogWarning("[Bubble] 消去タイマーが止まっていたので消します");
            CancelHideTimer();
            hideRoutine = StartCoroutine(HideAfter(0f));
            hideStartTime = now;
            return;
        }

        if (now - lastTextTime < staleHideSeconds) return;

        Debug.LogWarning($"[Bubble] 文字が変わらないまま {staleHideSeconds} 秒たったので消します（chat_end が届いていない）");
        hideRoutine = StartCoroutine(HideAfter(0f));
        hideStartTime = now;
    }

    // ============================================================
    // 外部から呼ばれる
    // ============================================================

    /// <summary>
    /// text_chunk を受け取る。bubble_break 後の最初の1回は新規、以降は追記。
    /// </summary>
    public void AppendText(string text)
    {
        if (string.IsNullOrEmpty(text)) return;

        // 考え中の点は、最初の本文で置き換える
        StopThinking();

        if (startNewBubble)
        {
            currentText = text;
            startNewBubble = false;
            if (errorStyle) ApplyStyle(error: false);
        }
        else
        {
            currentText += text;
        }

        ApplyText();
        lastTextTime = Time.realtimeSinceStartup;
        Show();

        // 発話中は消さない。chat_end が来てからタイマーを開始する。
        CancelHideTimer();
    }

    /// <summary>
    /// bubble_break。次の text_chunk から新しい吹き出しにする。
    /// v14 でツールの前置きと本文を分けるために入ったメッセージ。
    /// </summary>
    public void BreakBubble()
    {
        startNewBubble = true;
    }

    /// <summary>
    /// chat_end。ここから消去タイマーを開始する。
    /// full_text が渡されれば、取りこぼし対策として最終確定に使う。
    /// </summary>
    public void EndSpeech(string fullText = null)
    {
        // 本文が届かないまま終わったときも、点を残さない
        StopThinking();
        if (string.IsNullOrEmpty(fullText) && string.IsNullOrEmpty(currentText))
        {
            // 何も言わずに終わった（エラーや取り消し）。空の吹き出しを残さず消す
            HideImmediately();
            return;
        }
        if (!string.IsNullOrEmpty(fullText) && string.IsNullOrEmpty(currentText))
        {
            // text_chunk を取りこぼしていた場合の保険。
            // bubble_break で分割済みのときは上書きしない。
            if (errorStyle) ApplyStyle(error: false);
            currentText = fullText;
            ApplyText();
            Show();
        }

        startNewBubble = true;
        StartHideTimer(currentText.Length);
    }

    /// <summary>
    /// error。サーバー側やネットワークで失敗したときに、
    /// 黙って何も出ないのを避けるため吹き出しに出す。
    /// </summary>
    public void ShowError(string message)
    {
        if (string.IsNullOrEmpty(message)) return;

        StopThinking();

        currentText = message;
        startNewBubble = true;

        // エラーは紺の地に白い文字にして、ライムの返事と見分けられるようにする
        ApplyStyle(error: true);
        ApplyText();
        Show();
        StartHideTimer(currentText.Length);
    }

    /// <summary>
    /// 即座に隠す。
    /// </summary>
    public void HideImmediately()
    {
        StopThinking();
        CancelHideTimer();
        if (fadeRoutine != null) StopCoroutine(fadeRoutine);

        canvasGroup.alpha = 0f;
        canvasGroup.blocksRaycasts = false;
        currentText = "";
        startNewBubble = true;
    }

    /// <summary>
    /// 考え中。返事の本文が届くまで、吹き出しの中で点を動かす。
    ///
    /// 以前は入力小窓の欄に「考えているよ…」と出るだけで、
    /// 小窓を閉じているとライムが考えているのか分からなかった。
    /// </summary>
    public void ShowThinking()
    {
        CancelHideTimer();
        StopThinking();

        thinking = true;
        if (errorStyle) ApplyStyle(error: false);
        // 最初の text_chunk で点を置き換えて、新しい吹き出しとして始める
        startNewBubble = true;
        thinkingRoutine = StartCoroutine(AnimateThinking());
        Show();
    }

    private IEnumerator AnimateThinking()
    {
        var wait = new WaitForSecondsRealtime(0.4f);
        int count = 0;
        while (true)
        {
            // 「・」「・・」「・・・」を繰り返す
            count = count % 3 + 1;
            currentText = new string('・', count);
            ApplyText();
            yield return wait;
        }
    }

    private void StopThinking()
    {
        if (thinkingRoutine != null)
        {
            StopCoroutine(thinkingRoutine);
            thinkingRoutine = null;
        }
        if (!thinking) return;
        thinking = false;
        currentText = "";
    }

    // ============================================================
    // 本文の反映
    // ============================================================

    private void ApplyText()
    {
        if (label == null) return;

        float innerWidth = bubbleWidth - padding * 2f;
        float maxTextHeight = maxBubbleHeight - padding * 2f;

        // 上限を超えるなら、収まるまで古い行から削る。
        // スクロールバーはマスコットには重いので出さない。
        int guard = 0;
        while (MeasureHeight(currentText, innerWidth) > maxTextHeight && guard < 200)
        {
            string trimmed = TrimFirstLine(currentText);
            if (trimmed == currentText || string.IsNullOrEmpty(trimmed)) break;

            currentText = trimmed;
            guard++;
        }

        label.text = currentText;

        // LayoutGroup に本文の高さを伝える。
        // これがないと1フレーム遅れて箱が伸びるため、
        // ストリーミング中に本文がはみ出して見える。
        if (layoutElement != null)
        {
            layoutElement.preferredHeight = MeasureHeight(currentText, innerWidth);
        }

        // 今フレームのうちに箱のサイズを確定させる
        LayoutRebuilder.ForceRebuildLayoutImmediate(rectTransform);

        // 幅は ContentSizeFitter が触らないので、念のため戻しておく
        rectTransform.sizeDelta = new Vector2(bubbleWidth, rectTransform.sizeDelta.y);
    }

    /// <summary>
    /// 指定幅で本文を組んだときの高さ(px)を返す。
    /// 実際のレイアウトを変えずに測れる。
    /// </summary>
    private float MeasureHeight(string text, float width)
    {
        if (label == null || string.IsNullOrEmpty(text)) return 0f;
        return label.GetPreferredValues(text, width, 0f).y;
    }

    /// <summary>
    /// 先頭の1文（または改行まで）を削る。
    /// 句点で切ると読みやすさが保てる。
    /// </summary>
    private string TrimFirstLine(string text)
    {
        if (string.IsNullOrEmpty(text)) return "";

        int idx = text.IndexOf('\n');
        int period = text.IndexOf('。');

        if (period >= 0 && (idx < 0 || period < idx))
        {
            idx = period;
        }

        if (idx < 0 || idx + 1 >= text.Length)
        {
            // 区切りが見つからない場合は先頭20文字を削る
            return text.Length > 20 ? text.Substring(20) : "";
        }

        return text.Substring(idx + 1);
    }

    // ============================================================
    // 位置の更新（ライムへの追従と画面端での反転）
    // ============================================================

    private void UpdatePosition()
    {
        Vector3 anchorPosition;
        if (avatarPresentation != null) {
            if (!avatarPresentation.TryGetSpeechAnchor(out anchorPosition)) return;
        } else {
            if (anchorTarget == null) return;
            anchorPosition = anchorTarget.position;
        }

        // ライムの大きさに合わせて吹き出しも縮める。
        // bubbleWidth・rect の大きさは Canvas の単位なので、画面の画素で比べるときは倍率 s を掛ける。
        // ライムからの離れ具合（offset）は、ライムの見た目の倍率 c で縮める
        float s = ApplyUiScale();
        float c = MascotScale.Character;

        Camera cam = Camera.main;

        Vector3 screenPos = cam != null
            ? cam.WorldToScreenPoint(anchorPosition)
            : new Vector3(Screen.width * 0.5f, Screen.height * 0.5f, 0f);

        // 右に出したときに吹き出しの右端がウィンドウからはみ出すなら左へ反転
        float rightEdge = screenPos.x + offset.x * c + bubbleWidth * 0.5f * s;
        bool shouldShowOnRight = rightEdge <= Screen.width;

        if (shouldShowOnRight != showingOnRight)
        {
            showingOnRight = shouldShowOnRight;
            FlipTail();
        }

        float dx = (showingOnRight ? offset.x : -offset.x) * c;
        rectTransform.position = new Vector3(
            screenPos.x + dx,
            screenPos.y + offset.y * c,
            0f
        );

        ClampToScreen(s);
    }

    /// <summary>
    /// Canvas の倍率を MascotScale.Ui に合わせ、その倍率を返す。
    /// </summary>
    private float ApplyUiScale()
    {
        float s = MascotScale.Ui;
        if (canvasScaler != null)
        {
            // CanvasScaler があると Canvas の倍率は毎回これで上書きされる。
            // シーンでは Constant Pixel Size にしてあり、そのとき scaleFactor が倍率になる
            if (!Mathf.Approximately(canvasScaler.scaleFactor, s)) canvasScaler.scaleFactor = s;
        }
        else if (rootCanvas != null && !Mathf.Approximately(rootCanvas.scaleFactor, s))
        {
            rootCanvas.scaleFactor = s;
        }
        return s;
    }

    /// <summary>
    /// ウィンドウの外に出ないよう押し戻す。
    /// 吹き出しはウィンドウの内側にしか描けないため。
    /// </summary>
    private void ClampToScreen(float scale)
    {
        Vector3 pos = rectTransform.position;
        float halfW = rectTransform.rect.width * 0.5f * scale;
        float halfH = rectTransform.rect.height * 0.5f * scale;

        pos.x = Mathf.Clamp(pos.x, halfW, Screen.width - halfW);
        pos.y = Mathf.Clamp(pos.y, halfH, Screen.height - halfH);

        rectTransform.position = pos;
    }

    private void FlipTail()
    {
        // 小さい角（しっぽの代わり）を、ライムのいる側へ
        if (background != null && shapeRight != null && shapeLeft != null)
        {
            background.sprite = showingOnRight ? shapeRight : shapeLeft;
        }

        if (tail == null) return;

        Vector3 scale = tail.localScale;
        scale.x = Mathf.Abs(scale.x) * (showingOnRight ? 1f : -1f);
        tail.localScale = scale;

        Vector2 anchored = tail.anchoredPosition;
        anchored.x = Mathf.Abs(anchored.x) * (showingOnRight ? -1f : 1f);
        tail.anchoredPosition = anchored;
    }

    // ============================================================
    // 表示 / 消去
    // ============================================================

    private void Show()
    {
        if (fadeRoutine != null) StopCoroutine(fadeRoutine);
        fadeRoutine = StartCoroutine(FadeTo(1f, fadeInSeconds));

        canvasGroup.blocksRaycasts = true;
        UpdatePosition();
    }

    private void StartHideTimer(int charCount)
    {
        CancelHideTimer();

        float duration = baseDuration + charCount * secondsPerChar;
        duration = Mathf.Clamp(duration, minDuration, maxDuration);

        hideStartTime = Time.realtimeSinceStartup;
        hideRoutine = StartCoroutine(HideAfter(duration));
    }

    private void CancelHideTimer()
    {
        if (hideRoutine != null)
        {
            StopCoroutine(hideRoutine);
            hideRoutine = null;
        }
    }

    private IEnumerator HideAfter(float seconds)
    {
        float elapsed = 0f;
        float wallClock = 0f;

        // ポインタ判定がどうであれ、この秒数を超えたら必ず消す。
        // 以前はここに上限が無く、Input.mousePosition が吹き出しの矩形内で
        // 固まると吹き出しが永久に残っていた。
        float hardLimit = seconds + pointerHoldLimit;

        while (elapsed < seconds && wallClock < hardLimit)
        {
            wallClock += Time.deltaTime;

            // 読んでいる最中に消えるのが一番ストレスなので、
            // カーソルが吹き出しの上にある間はタイマーを止める。
            if (!IsPointerOverBubble())
            {
                elapsed += Time.deltaTime;
            }
            yield return null;
        }

        if (fadeRoutine != null) StopCoroutine(fadeRoutine);
        fadeRoutine = StartCoroutine(FadeTo(0f, fadeOutSeconds));
        yield return fadeRoutine;

        canvasGroup.blocksRaycasts = false;
        currentText = "";
        startNewBubble = true;
        hideRoutine = null;
    }

    private bool IsPointerOverBubble()
    {
        if (rectTransform == null) return false;

        // ウィンドウが非フォーカスのとき Input.mousePosition は更新されず、
        // 最後の座標のまま固まる。デスクトップマスコットでは Flutter 側の
        // 入力小窓を操作している時間が長く、その固まった座標が吹き出しの上に
        // 乗っていると「カーソルが乗り続けている」と誤判定してしまう。
        // 信用できないので、非フォーカス時は乗っていない扱いにする。
        if (!Application.isFocused) return false;

        // 以前は Input.mousePosition を読んでいた。このプロジェクトは入力を
        // Input System だけにしている（Active Input Handling = Input System Package）ので、
        // 旧 Input クラスを読むと例外になる。消去タイマーのコルーチンがそこで止まり、
        // ライムをクリックしてフォーカスがある間に返事が終わると、吹き出しが消えなかった。
        var mouse = Mouse.current;
        if (mouse == null) return false;

        // Canvas は Screen Space - Overlay なので camera は null でよい。
        return RectTransformUtility.RectangleContainsScreenPoint(
            rectTransform,
            mouse.position.ReadValue(),
            null
        );
    }

    private IEnumerator FadeTo(float targetAlpha, float seconds)
    {
        float start = canvasGroup.alpha;

        if (seconds <= 0f)
        {
            canvasGroup.alpha = targetAlpha;
            fadeRoutine = null;
            yield break;
        }

        float elapsed = 0f;
        while (elapsed < seconds)
        {
            elapsed += Time.deltaTime;
            canvasGroup.alpha = Mathf.Lerp(start, targetAlpha, elapsed / seconds);
            yield return null;
        }

        canvasGroup.alpha = targetAlpha;
        fadeRoutine = null;
    }
}