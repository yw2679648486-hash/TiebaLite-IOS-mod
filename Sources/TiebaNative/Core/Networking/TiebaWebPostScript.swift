// 官方电脑版网页「发贴」窗口的操作脚本（fork 新增）。只依赖 Foundation，可在电脑上离线测试。
//
// 吧页顶栏的「发贴」会打开发布窗口（.publisher-warp），标题和正文各是一个 Quill 编辑器。
// 网页发布成功后自己关掉窗口，失败时保留内容并弹出提示，结果据此判断。
// 公共函数和返回格式与回帖共用 TiebaWebReplyScript。
import Foundation

enum TiebaWebPostScript {
  /// 页面处于哪个阶段：captcha / forum / loading。
  static func status(forum id: String) -> String { wrap("return forumStatus(\(literal(id)));") }

  /// 打开发布窗口。click 为 false 时只查看状态。
  static func open(click: Bool) -> String { wrap("return openPublisher(\(click));") }

  static func fill(title: String, text: String) -> String {
    wrap("return fillPost(\(literal(title)), \(literal(text)));")
  }

  /// 选择版块分区，name 与网页显示的分区名一致。
  static func plate(_ name: String) -> String { wrap("return choosePlate(\(literal(name)));") }

  static func attach(base64: String, name: String, type: String) -> String {
    wrap("return attachPost(\(literal(base64)), \(literal(name)), \(literal(type)));")
  }

  static let uploads = wrap("return postUploads();")
  static let publish = wrap("return publishPost();")
  static let result = wrap("return postResult();")

  private static func literal(_ text: String) -> String { TiebaWebReplyScript.literal(text) }
  private static func wrap(_ body: String) -> String {
    TiebaWebReplyScript.wrap(body, extra: library)
  }

  private static let library = #"""
  const forumStatus = id => {
    const wall = captchaPage();
    if (wall) return wall;
    const bar = owner(document.querySelector('.top-bar-wrapper'), 'getMenulist');
    // 偶尔仍会给旧版网页（右侧有「去新版」），这里的脚本不认旧版，换成新版重开一次。
    if (!bar && !sessionStorage.tiebaliteNew && [...document.querySelectorAll('a, button, div, span')]
      .some(e => !e.children.length && e.textContent.trim() === '去新版')) {
      sessionStorage.tiebaliteNew = '1';
      document.cookie = 'TIEBA_NEW_PC=1; path=/';
      location.reload();
      return { state: 'loading' };
    }
    const info = bar && bar.frsBottomData;
    // 吧信息到了才知道能不能发，也用来确认没有打开别的吧。
    if (!info || !info.fid) return { state: 'loading' };
    if (id && String(info.fid) !== id) return { state: 'other', text: String(info.fname || '') };
    // 登录后菜单里才有「消息」。
    const login = (bar.getMenulist || []).some(e => e && e.name === '消息');
    // 分区和标题前缀随帖子列表一起到，打开发布窗口前要等它。ids 非空表示已到。
    const tabs = document.querySelector('.main-tab');
    return { state: 'forum', login, ids: tabs && tabs.children.length ? ['tabs'] : [] };
  };

  const publisher = () => owner(document.querySelector('.publisher-warp'), 'handlePublish');
  const part = selector => document.querySelector('.publisher-warp .image-post ' + selector);
  const titleBox = () => part('.post-title .ql-editor');
  const bodyBox = () => part('.content-box .ql-editor');
  const quillOf = editor => {
    const vm = owner(editor, 'getEditorContext');
    const context = vm && vm.getEditorContext();
    return (context && context.quill) || null;
  };

  const openPublisher = click => {
    if (publisher() && quillOf(titleBox()) && quillOf(bodyBox())) return { state: 'ready' };
    const bar = owner(document.querySelector('.top-bar-wrapper'), 'onPost');
    if (!bar) return { state: 'missing' };
    if (click && !publisher()) bar.onPost();
    return { state: 'waiting', text: toast() };
  };

  const fillPost = (title, text) => {
    const head = quillOf(titleBox()), body = quillOf(bodyBox());
    if (!head || !body) return { state: 'missing' };
    head.setText(title, 'user');
    body.setText(text, 'user');
    return { state: 'filled', text: textOf(titleBox()) + '\n' + textOf(bodyBox()) };
  };

  const choosePlate = name => {
    const label = [...document.querySelectorAll('.publisher-warp .plate-label')]
      .find(e => e.textContent.trim() === name);
    if (!label) return { state: 'missing' };
    if (!label.classList.contains('active')) label.click();
    return { state: 'filled' };
  };

  // 图片按顺序接在正文后面。后台网页没有真正的光标，要告诉编辑器插在末尾。
  const attachPost = (base64, name, type) => {
    const quill = quillOf(bodyBox());
    const uploader = quill && quill.imageUploader;
    if (!uploader || !uploader.selectLocalImage) return { state: 'missing' };
    quill.getSelection = () => ({ index: Math.max(0, quill.getLength() - 1), length: 0 });
    return pickFile(() => uploader.selectLocalImage(), base64, name, type);
  };

  // 上传失败时网页不报错，只留下没有编号的图片，所以要主动检查。
  const postUploads = () => {
    const quill = quillOf(bodyBox());
    if (!quill) return { state: 'missing' };
    const items = quill.getContents().ops.map(e => e.insert).filter(e => e && typeof e === 'object');
    const images = items.map(e => e.tbimage).filter(Boolean);
    const good = e => /^[1-9]\d*$/.test(String(e.idx || ''));
    if (images.some(e => !good(e)) || items.some(e => e.imageBlot && e.imageBlot.isError)) {
      return { state: 'failed', text: toast() };
    }
    return { state: 'uploading', ids: images.map(e => String(e.idx)), text: toast() };
  };

  // 只旁听发帖接口的回执，取新帖编号和拒绝原因，不改请求。
  const listen = () => {
    const receipt = window.tiebaLiteReceipt = {};
    if (window.tiebaLiteListening) return;
    window.tiebaLiteListening = true;
    const open = XMLHttpRequest.prototype.open;
    XMLHttpRequest.prototype.open = function (method, url, ...rest) {
      if (String(url).includes('/c/c/thread/add_pc')) {
        this.addEventListener('load', () => {
          try {
            const root = JSON.parse(this.responseText);
            const data = root.data || {};
            window.tiebaLiteReceipt = {
              id: String(root.tid || data.tid || ''),
              text: String(root.error_msg || root.errmsg || data.error_msg || ''),
            };
          } catch (e) { window.tiebaLiteReceipt = receipt; }
        });
      }
      return open.call(this, method, url, ...rest);
    };
  };

  const publishPost = () => {
    const vm = publisher();
    const button = document.querySelector('.publisher-warp .issue-btn');
    if (!vm || !button) return { state: 'missing' };
    if (vm.isPublishLoading) return { state: 'disabled' };
    listen();
    // 页面重载后这个标记会消失，避免把「窗口不见了」误判成已发送。
    window.tiebaLitePublished = true;
    button.click();
    return { state: 'clicked' };
  };

  const postResult = () => {
    if (!window.tiebaLitePublished) return { state: 'gone' };
    const popup = captchaPopup();
    if (popup) return popup;
    const vm = publisher();
    const receipt = window.tiebaLiteReceipt || {};
    if (!vm) {
      const id = /^[1-9]\d*$/.test(receipt.id || '') ? [receipt.id] : [];
      return { state: 'sent', ids: id, text: toast() };
    }
    if (vm.isPublishLoading) return { state: 'sending' };
    const tip = [...document.querySelectorAll('.publisher-warp .image-post .error-tips')]
      .filter(visible).map(e => e.textContent.trim()).filter(Boolean)[0];
    return { state: 'kept', text: tip || toast() || receipt.text || '' };
  };
  """#
}
