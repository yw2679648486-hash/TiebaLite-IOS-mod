// 官方电脑版网页的操作脚本（fork 新增）。只依赖 Foundation，可在电脑上离线测试。
//
// 网页是 Vue 2 应用，组件实例挂在根元素的 __vue__ 上，楼层和楼中楼都能按编号精确匹配，
// 不靠昵称或位置猜。网页发送成功后会清空并收起回复框，失败时保留内容并弹出提示，
// 结果据此判断。每段脚本返回一个 JSON 字符串，对应 Reply。
import Foundation

enum TiebaWebReplyScript {
  struct Reply: Decodable, Equatable, Sendable {
    var state: String
    var text: String?
    var login: Bool?
    var ids: [String]?
    /// 安全验证区域在页面里的位置：x、y、宽、高。
    var rect: [Double]?
  }

  struct Place: Sendable {
    var post: String?
    var child: String?
    fileprivate var arguments: String {
      "\(TiebaWebReplyScript.literal(post ?? "")), \(TiebaWebReplyScript.literal(child ?? ""))"
    }
  }

  /// 页面处于哪个阶段：captcha / thread / loading。
  static let status = wrap("return status();")

  /// 打开目标的回复框。click 为 false 时只查看状态。
  static func open(_ place: Place, click: Bool) -> String {
    wrap("return open(\(place.arguments), \(click));")
  }

  static func fill(_ place: Place, text: String) -> String {
    wrap("return fill(\(place.arguments), \(literal(text)));")
  }

  static func attach(_ place: Place, base64: String, name: String, type: String) -> String {
    wrap("return attach(\(place.arguments), \(literal(base64)), \(literal(name)), \(literal(type)));")
  }

  static func uploads(_ place: Place) -> String { wrap("return uploads(\(place.arguments));") }

  static func publish(_ place: Place) -> String { wrap("return publish(\(place.arguments));") }

  static func result(_ place: Place, before: [String]) -> String {
    let list = before.map(literal).joined(separator: ",")
    return wrap("return result(\(place.arguments), [\(list)]);")
  }

  static func parse(_ json: String?) -> Reply? {
    guard let data = json?.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(Reply.self, from: data)
  }

  /// JSON 字符串同时是合法的 JS 字面量，正文里的引号、换行和标签都不会变成代码。
  static func literal(_ text: String) -> String {
    guard let data = try? JSONEncoder().encode([text]),
          let json = String(data: data, encoding: .utf8) else { return "\"\"" }
    return String(json.dropFirst().dropLast())
  }

  /// extra：发帖脚本在公共函数之后追加自己的函数。
  static func wrap(_ body: String, extra: String = "") -> String {
    "(() => { \(library)\n\(extra)\n const run = () => { \(body) }; return JSON.stringify(run()); })()"
  }

  private static let library = #"""
  const visible = e => !!e && e.getClientRects().length > 0;
  const idOf = e => {
    const data = e && e.__vue__ && e.__vue__.commentData;
    return data && data.id ? String(data.id) : '';
  };
  const toast = () => [...document.querySelectorAll('.toast__content')]
    .filter(visible).map(e => e.textContent.trim()).filter(Boolean).pop() || '';
  const floors = () => [...document.querySelectorAll('.pb-comment-item')];
  const floorOf = pid => floors().find(e => idOf(e) === pid);
  const hostOf = (pid, child) => {
    if (!pid) return document.querySelector('.pc-reply-box');
    const floor = floorOf(pid);
    if (!floor || !child) return floor;
    return [...floor.querySelectorAll('.pb-lzl-item')].find(e => idOf(e) === child);
  };
  // 楼层里还嵌着楼中楼，回复楼层时必须跳过属于楼中楼的按钮和输入框。
  const own = (host, child, selector) => !host ? null :
    [...host.querySelectorAll(selector)].find(e => child || !e.closest('.pb-lzl-item')) || null;
  const editorOf = (pid, child) => own(hostOf(pid, child), child, '.ql-editor');
  const owner = (element, key) => {
    for (let e = element; e; e = e.parentElement) {
      for (let vm = e.__vue__; vm; vm = vm.$parent) if (key in vm) return vm;
    }
    return null;
  };
  const buttonOf = editor => {
    for (let e = editor; e; e = e.parentElement) {
      const button = e.querySelector('.publish-btn');
      if (button) return button;
    }
    return null;
  };
  const textOf = editor => (editor.innerText || '').trim();
  const listed = pid => {
    if (!pid) return floors().map(idOf);
    const floor = floorOf(pid);
    const data = floor && floor.__vue__.commentData;
    const list = data && data.sub_post_list && data.sub_post_list.sub_post_list;
    return Array.isArray(list) ? list.map(e => String(e.id)) : [];
  };

  const captcha = box => {
    if (!box) return { state: 'captcha' };
    const r = box.getBoundingClientRect();
    // 放大以后 scrollX 不一定等于布局视口的位置，用 visualViewport 换算。
    const view = window.visualViewport;
    const x = view ? view.pageLeft - view.offsetLeft : scrollX;
    const y = view ? view.pageTop - view.offsetTop : scrollY;
    return { state: 'captcha', rect: [r.left + x, r.top + y, r.width, r.height] };
  };
  // 打开网页时的整页验证。
  const captchaPage = () => {
    if (!document.title.includes('安全验证')) return null;
    return captcha([...document.querySelectorAll('body *')].filter(e => {
      if (!visible(e) || e.getBoundingClientRect().width < 150) return false;
      const text = e.innerText || '';
      return text.includes('安全验证') && text.includes('反馈');
    }).pop());
  };
  // 点了发布以后，网页内弹出的验证。通过后网页会自己接着提交。
  // 验证组件的类名是随机的，只能按「挂在 body 下、悬浮、不占满屏幕、写着验证」来认；含编辑器的是贴吧自己的窗口。
  const captchaBox = () => {
    const pinned = document.querySelector('[data-tiebalite-captcha]');
    if (visible(pinned)) return pinned;
    for (const root of [...document.body.children].reverse()) {
      if (root.id === 'app' || root.querySelector('[contenteditable], textarea, .publisher-warp, .pc-reply-box')) continue;
      if (!(root.textContent || '').includes('验证')) continue;
      const box = [root, ...root.querySelectorAll('div')].find(e => {
        if (getComputedStyle(e).position !== 'fixed' || !visible(e)) return false;
        const r = e.getBoundingClientRect();
        const text = e.innerText || '';
        return r.width >= 200 && r.width <= 640 && r.height >= 30 && text.includes('验证')
          && (/反馈|刷新|开始|拖动|滑/.test(text) || !!e.querySelector('canvas, img'));
      });
      if (box) return box;
    }
    return null;
  };
  const captchaPopup = () => {
    const box = captchaBox();
    if (!box) return null;
    // 它原本固定在屏幕中央，放大时会跟着视口跑，对不准。改成钉在页面当前位置，四周用白色盖住网页。
    if (!box.dataset.tiebaliteCaptcha) {
      box.dataset.tiebaliteCaptcha = '1';
      const view = window.visualViewport;
      const pin = {
        position: 'absolute', left: '40px', top: Math.round((view ? view.pageTop : scrollY) + 40) + 'px',
        right: 'auto', bottom: 'auto', margin: '0', transform: 'none', background: '#fff', 'box-shadow': '0 0 0 6000px #fff',
      };
      for (let e = box.parentElement; e && e !== document.body; e = e.parentElement) {
        e.style.setProperty('position', 'static', 'important');
      }
      for (const key in pin) box.style.setProperty(key, pin[key], 'important');
    }
    // 钉住以后按排版位置报坐标：放大期间视口换算会在两个值之间来回跳。
    let x = 0, y = 0;
    for (let e = box; e; e = e.offsetParent) { x += e.offsetLeft; y += e.offsetTop; }
    return { state: 'captcha', rect: [x, y, box.offsetWidth, box.offsetHeight] };
  };

  const status = () => {
    const wall = captchaPage();
    if (wall) return wall;
    const box = document.querySelector('.pc-reply-box');
    if (box && box.__vue__) return { state: 'thread', login: !!box.__vue__.isLogin };
    return { state: 'loading' };
  };

  const open = (pid, child, click) => {
    if (editorOf(pid, child)) return { state: 'ready' };
    const host = hostOf(pid, child);
    if (!host) {
      const floor = child && floorOf(pid);
      const more = floor && floor.querySelector('.show-more-lzl');
      if (more && click) more.click();
      return { state: more ? 'waiting' : 'missing', text: toast() };
    }
    const target = pid ? own(host, child, '.reply') : host.querySelector('.reply-input');
    if (target && click) {
      host.scrollIntoView({ block: 'center' });
      target.click();
    }
    return { state: 'waiting', text: toast() };
  };

  const fill = (pid, child, text) => {
    const editor = editorOf(pid, child);
    if (!editor) return { state: 'missing' };
    const vm = owner(editor, 'getEditorContext');
    const context = vm && vm.getEditorContext();
    const quill = context && context.quill;
    if (quill) {
      quill.setText(text, 'user');
    } else {
      editor.focus();
      document.execCommand('selectAll', false);
      document.execCommand('insertText', false, text);
    }
    return { state: 'filled', text: textOf(editor) };
  };

  // 网页的选图按钮会临时创建一个文件输入框。这里接住它，直接放入 App 已选好的图片。
  const pickFile = (select, base64, name, type) => {
    const raw = atob(base64);
    const bytes = new Uint8Array(raw.length);
    for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
    const box = new DataTransfer();
    box.items.add(new File([bytes], name, { type }));
    const create = document.createElement;
    let input = null;
    document.createElement = function (tag, ...rest) {
      const element = create.call(document, tag, ...rest);
      if (String(tag).toLowerCase() === 'input') { input = element; element.click = () => {}; }
      return element;
    };
    try { select(); } finally { document.createElement = create; }
    if (!input) return { state: 'missing', text: toast() };
    input.files = box.files;
    input.dispatchEvent(new Event('change'));
    return { state: 'attached' };
  };

  const attach = (pid, child, base64, name, type) => {
    const vm = owner(editorOf(pid, child), 'onSelectImgs');
    return vm ? pickFile(() => vm.onSelectImgs(), base64, name, type) : { state: 'missing' };
  };

  // ids 为已上传成功的图片。失败时网页不会报错，只是缺图片编号，所以要主动检查。
  const uploads = (pid, child) => {
    const vm = owner(editorOf(pid, child), 'selectedFilesInfo');
    if (!vm) return { state: 'missing' };
    const files = [...vm.selectedFilesInfo];
    const failed = files.find(e => e.isError || (e.picRes && e.picRes.errMsg));
    if (failed) return { state: 'failed', text: (failed.picRes && failed.picRes.errMsg) || '' };
    const ids = files.filter(e => e.picRes && e.picRes.picId).map(e => String(e.picRes.picId));
    return { state: 'uploading', ids, text: toast() };
  };

  const publish = (pid, child) => {
    const editor = editorOf(pid, child);
    const button = editor && buttonOf(editor);
    if (!button) return { state: 'missing' };
    if (button.disabled || button.getAttribute('disabled') !== null || button.className.includes('disabled')) {
      return { state: 'disabled' };
    }
    const ids = listed(pid);
    // 页面重载后这个标记会消失，避免把「回复框不见了」误判成已发送。
    window.tiebaLitePublished = true;
    button.click();
    return { state: 'clicked', ids };
  };

  const result = (pid, child, before) => {
    if (!window.tiebaLitePublished || !hostOf(pid, child)) return { state: 'gone' };
    const popup = captchaPopup();
    if (popup) return popup;
    const editor = editorOf(pid, child);
    const vm = editor && owner(editor, 'selectedFilesInfo');
    const empty = !editor || (textOf(editor) === '' && !(vm && vm.selectedFilesInfo.length));
    if (empty) {
      const added = listed(pid).filter(e => e && !before.includes(e));
      return { state: 'sent', ids: pid && added.length !== 1 ? [] : added.slice(0, 1) };
    }
    const state = owner(editor, 'publishLoading');
    if (state && state.publishLoading) return { state: 'sending' };
    const tips = document.querySelector('.error-tips');
    return { state: 'kept', text: toast() || (visible(tips) ? tips.textContent.trim() : '') };
  };
  """#
}
