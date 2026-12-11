/* app.js — FanControl 交互与渲染 */
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  /* 发布前把下面的仓库地址换成你的 GitHub 仓库 */
  var REPO_URL = 'https://github.com/GeLith/AlienFanSuite';

  var L = function (s) { return window.I18N ? window.I18N.t(s) : s; };
  var LZ = function (el, zh) { return window.I18N ? window.I18N.setText(el, zh) : (el.textContent = zh); };
  var IH = function (el, html) { return window.I18N ? window.I18N.setHTML(el, html) : (el.innerHTML = html); };

  /* ---------- 高频更新基础设施 ----------
     telemetry 每秒推送，renderState 会被反复调用。缓存 DOM 引用 + 脏值写入，
     避免重复的 querySelector / innerHTML 重建 / 全树 i18n apply。 */
  var E = {};                       /* 常用元素引用缓存，init 时一次性采集 */
  var lastText = Object.create(null); /* 文本内容脏值表 */
  var lastAttr = Object.create(null); /* SVG 属性脏值表 */
  var lastClass = Object.create(null);/* class 状态脏值表 */
  var pendingCurveDraw = false;      /* drawCurve 的 rAF 合帧标记 */
  var stageRect = null;              /* 拖动期间缓存绘图区矩形，避免每拍强制布局 */

  function setText(el, key, text) {
    if (!el) return;
    if (lastText[key] === text) return;
    lastText[key] = text;
    if (el.textContent !== text) el.textContent = text;
  }
  function setAttr(el, key, name, val) {
    if (!el) return;
    var k = key + '|' + name;
    if (lastAttr[k] === val) return;
    lastAttr[k] = val;
    el.setAttribute(name, val);
  }
  function setClass(el, key, cls, on) {
    if (!el) return;
    var k = key + '|' + cls;
    if (lastClass[k] === on) return;
    lastClass[k] = on;
    el.classList.toggle(cls, on);
  }
  /* 语言切换后清脏值表，强制下一拍 renderState 重写所有动态文案 */
  function invalidateTextCache() {
    lastText = Object.create(null);
    if (AF.lastState) renderState(AF.lastState);
  }

  var TEMP_MIN = 30, TEMP_MAX = 100;
  /* 染色阈值：日常轻载不该变色，只有真偏热才用语义色。始终按摄氏度判断 */
  var TEMP_WARM = 76, TEMP_HOT = 90;
  /* 温度显示单位：0=摄氏 1=华氏。只影响显示字符串，内部温度值/曲线/阈值全部保持摄氏度 */
  var tempUnit = 0;
  function dispTemp(c) {
    return tempUnit === 1 ? Math.round(c * 9 / 5 + 32) : c;
  }
  function tempSuffix() { return tempUnit === 1 ? '°F' : '°C'; }
  /* 环表弧长：r=52 扫 270° = 52 × 3π/2 ≈ 245.05，必须与 CSS 的 dasharray 一致 */
  var ARC_LEN = 245.05;
  var curvePoints = [];      /* [{t, b}] 工作副本 */
  var activeName = '';
  var dragging = -1;
  var lastGMode = -1;
  var lastPower = -999;
  var driverStatus = null;

  /* 散热模式原始码 → 中文名（依据 Linux 内核 alienware-wmi 官方文档 + AWCC WMI 枚举）
     USTT = User Selectable Thermal Table（用户可选散热表），m15 R7 使用这一组 */
  var POWER_NAMES = {
    0x00: '自定义 / 手动',
    0x96: '安静（旧款）',
    0x97: '平衡（旧款）',
    0x98: '性能（旧款）',
    0x99: '全速（旧款）',
    0xA0: '平衡',
    0xA1: '平衡-性能',
    0xA2: '冷却',
    0xA3: '安静',
    0xA4: '性能',
    0xA5: '低功耗',
    0xAB: 'G 模式'
  };
  function powerName(raw) { return POWER_NAMES[raw] ? L(POWER_NAMES[raw]) : (L('档位 ') + raw); }

  /* ---------- 状态渲染 ---------- */
  /* 启动与状态栏设置：从 telemetry 的 settings 字段回显 */
  function renderAppSettings(st) {
    if (!st) return;
    setClass(E.swLaunch, 'launch', 'on', !!st.launchAtLogin);
    setClass(E.swMinimized, 'min', 'on', !!st.startMinimized);
    (E.tempSrcBtns || []).forEach(function (b) {
      setClass(b, 'tsrc' + b.dataset.source, 'active',
        parseInt(b.dataset.source, 10) === st.menuTempSource);
    });
    var u = st.tempUnit === 1 ? 1 : 0;
    if (u !== tempUnit) tempUnit = u;
    (E.tempUnitBtns || []).forEach(function (b) {
      setClass(b, 'tunit' + b.dataset.unit, 'active',
        parseInt(b.dataset.unit, 10) === tempUnit);
    });
    renderXAxis();
  }

  /* 系统监控：CPU / 内存环形表 + 迷你曲线。
     数据全部来自原生 systemMetrics，只读显示，与风扇控制逻辑完全隔离。 */
  var SYS_HISTORY = 40;
  function renderSystemMetrics(m) {
    if (!m) return;
    var cpu = m.cpu || {}, mem = m.memory || {};

    function pct(v) { return isFinite(v) ? Math.max(0, Math.min(100, Math.round(v))) : null; }

    // CPU 环表 + 读数
    var cu = pct(cpu.usage);
    setText(E.cpuPct, 'cpuPct', cu == null ? '--' : String(cu));
    /* 弧必须走内联 style：CSS 的 .dial-arc { stroke-dashoffset: 245.05 } 会覆盖
       presentation attribute，导致弧永远隐藏（风扇弧即因此用 style） */
    E.cpuArc.style.strokeDashoffset =
      (245.05 * (1 - (cu == null ? 0 : cu) / 100)).toFixed(2);
    var ghz = isFinite(cpu.freqGHz) ? cpu.freqGHz.toFixed(2) : '--';
    setText(E.cpuFreqTag, 'cpuFreqTag', ghz + ' GHz');
    setText(E.cpuFreqBadge, 'cpuFreqBadge', L(cpu.freqNominal ? '标称' : '实时'));
    setText(E.cpuUsage, 'cpuUsage', cu == null ? '--%' : cu + '%');

    // 内存环表 + 读数
    var mu = pct(mem.usage);
    setText(E.memPct, 'memPct', mu == null ? '--' : String(mu));
    E.memArc.style.strokeDashoffset =
      (245.05 * (1 - (mu == null ? 0 : mu) / 100)).toFixed(2);
    var usedGB = isFinite(mem.usedBytes) ? (mem.usedBytes / 1073741824).toFixed(1) : '--';
    var totalGB = isFinite(mem.totalBytes) ? (mem.totalBytes / 1073741824).toFixed(1) : '--';
    setText(E.memUsed, 'memUsed', usedGB + ' GB');
    setText(E.memGBTag, 'memGBTag', usedGB + ' / ' + totalGB + ' GB');

    drawSpark(E.cpuSparkLine, E.cpuSparkArea, cpu.history, 'cpuSpark');
    drawSpark(E.memSparkLine, E.memSparkArea, mem.history, 'memSpark');
  }

  /* 把历史数组画成 viewBox 200×48 的折线 + 填充面积 */
  function drawSpark(line, area, hist, key) {
    if (!line || !area || !hist || !hist.length) return;
    var n = hist.length;
    var pts = hist.map(function (v, i) {
      var x = n === 1 ? 0 : i / (n - 1) * 200;
      var y = 48 - (Math.max(0, Math.min(100, v)) / 100) * 44 - 2;
      return x.toFixed(1) + ',' + y.toFixed(1);
    });
    var d = 'M' + pts.join('L');
    setAttr(line, key + 'Line', 'd', d);
    setAttr(area, key + 'Area', 'd', d + 'L200,48L0,48Z');
  }

  function renderState(s) {
    if (!s) return;
    renderAppSettings(s.settings);
    renderSystemMetrics(s.systemMetrics);

    // 连接状态
    var connOn = !!s.connected;
    if (lastClass.connOn !== connOn) {
      lastClass.connOn = connOn;
      E.connPill.className = 'conn-pill ' + (connOn ? 'on' : 'off');
    }
    setText(E.connText, 'conn', connOn
      ? (s.info.fans + ' ' + L('风扇') + ' · ' + L('已连接'))
      : L('驱动未连接'));

    // 引擎主控：按钮与状态说明都取自真实运行状态 s.running
    var running = !!s.running;
    setText(E.btnEngine, 'engine', L(running ? '停用曲线' : '启用曲线'));
    setClass(E.btnEngine, 'engbtn', 'active', running);
    setClass(E.engineCenter, 'engcenter', 'running', running);
    setText(E.engineStateText, 'engstate', L(running
      ? '运行中 · 按当前曲线实时调节转速'
      : '未启用 · 风扇按开机 / BIOS 策略运转'));
    setText(E.engineMemText, 'engmem', L('已记住上次选择'));

    // 风扇：环内是「当前转速 / 最大转速」的百分比，右侧是绝对转速
    var fans = s.fans || [];
    [0, 1].forEach(function (i) {
      var f = fans[i];
      setText(E['g' + i + 'rpm'], 'g' + i + 'rpm', f ? String(f.rpm) : '----');
      setText(E['g' + i + 'boost'], 'g' + i + 'boost', f ? f.boost + '%' : '--%');
      setText(E['g' + i + 'max'], 'g' + i + 'max', f ? 'MAX ' + f.maxRpm : 'MAX ----');
      var pct = f && f.maxRpm ? Math.max(0, Math.min(100, f.rpm / f.maxRpm * 100)) : 0;
      setText(E['g' + i + 'pct'], 'g' + i + 'pct', f ? String(Math.round(pct)) : '--');
      /* 环进度走 stroke-dashoffset：值越小弧越长，用 CSS transition 平滑 */
      var off = (ARC_LEN * (1 - pct / 100)).toFixed(2);
      if (lastAttr['g' + i + 'off'] !== off) {
        lastAttr['g' + i + 'off'] = off;
        E['g' + i + 'arc'].style.strokeDashoffset = off;
      }
    });

    // 温度：数值放在独立 span 里，i18n 重写整棵树后引用依然有效
    var temps = s.temps || [];
    [0, 1].forEach(function (i) {
      var el = E['temp' + i];
      var v = temps[i];
      setText(E['t' + i + 'v'], 't' + i + 'v', v == null ? '--' : String(dispTemp(v)));
      var lvl = v == null ? '' : (v >= TEMP_HOT ? 'hot' : v >= TEMP_WARM ? 'warm' : 'cool');
      ['cool', 'warm', 'hot'].forEach(function (c) {
        setClass(el, 'temp' + i, c, c === lvl);
      });
    });
    var hottest = temps.length ? Math.max.apply(null, temps) : null;
    setText(E.topTemp, 'topTemp', (hottest == null ? '--' : dispTemp(hottest)) + tempSuffix());
    setClass(E.topTemp, 'topTemp', 'warm', hottest != null && hottest >= TEMP_WARM);
    setClass(E.topTemp, 'topTemp', 'hot', hottest != null && hottest >= TEMP_HOT);

    // 模式 / 目标：拆成固定文本节点，避免 IH() 触发的全树 i18n apply
    setText(E.tModeName, 'tModeName', powerName(s.currentPower));
    setText(E.tModeHex, 'tModeHex', '0x' +
      (s.currentPower >>> 0).toString(16).toUpperCase().padStart(2, '0'));
    var target = fans.length && fans[0].boost != null ? Math.round(fans[0].boost / 100 * 4800) : null;
    setText(E.tTargetVal, 'tTarget', target == null ? '--' : String(target));

    // 多级档位高亮（节点已缓存）
    var boost = fans.length && fans[0].boost != null ? fans[0].boost : -1;
    (E.steps || []).forEach(function (st) {
      setClass(st, 'step' + st.dataset.pct, 'active',
        Math.abs(parseInt(st.dataset.pct, 10) - boost) <= 3);
    });
    setText(E.levelCurrent, 'level', boost >= 0 ? boost + '%' : '--');
    /* 曲线接管时给多级调节明确视觉提示 */
    setClass(E.levels, 'levels', 'auto-managed', running);

    // 曲线工作点：脏值检查 + 数值格式化，避免无谓 setAttribute
    var cx = tx(hottest == null ? 30 : hottest).toFixed(1);
    var cy = ty(boost).toFixed(1);
    setAttr(E.cursorLine, 'cursorLine', 'x1', cx);
    setAttr(E.cursorLine, 'cursorLine', 'x2', cx);
    setAttr(E.cursorDot, 'cursorDot', 'cx', cx);
    setAttr(E.cursorDot, 'cursorDot', 'cy', cy);
    setText(E.roTemp, 'roTemp', (hottest == null ? '--' : dispTemp(hottest)) + tempSuffix());
    setText(E.roBoost, 'roBoost', boost >= 0 ? boost + '%' : '--');

    // 预设列表（仅在名称变化时重建，避免打断交互）
    if (s.activeName !== activeName) {
      activeName = s.activeName;
      loadCurveFromPresets(s.presets, s.activeName);
    }
    renderPresets(s.presets || [], s.activeName);

    // 模式列表
    if (s.currentPower !== lastPower || E.modeList.children.length === 0) {
      lastPower = s.currentPower;
      renderModes(s.powers || [], s.currentPower);
    }

    // G 模式开关：G 模式即 USTT 0xAB，两处状态以「读回标志」或「mode=0xAB」为准，
    // 避免切到 0xAB 后读回延迟导致开关不亮、或切走后仍亮
    var gOn = !!s.currentGMode || s.currentPower === 0xAB;
    if (gOn !== lastGMode) {
      lastGMode = gOn;
      E.gmodeSwitches.forEach(function (sw) { sw.classList.toggle('on', gOn); });
    }
  }

  /* 曲线横轴刻度：按显示单位换算标签文字。刻度位置与内部摄氏度映射不变 */
  function renderXAxis() {
    (E.xAxisNums || []).forEach(function (el) {
      var c = parseInt(el.dataset.c, 10);
      setText(el, 'xaxis' + c, String(dispTemp(c)));
    });
    (E.xAxisUnitEls || []).forEach(function (el, idx) {
      setText(el, 'xaxisUnit' + idx, tempSuffix());
    });
    setText(E.curveRange, 'curveRange', dispTemp(TEMP_MIN) + '–' + dispTemp(TEMP_MAX) + tempSuffix());
    (E.tempUnits || []).forEach(function (el) {
      setText(el, 'tu' + (el.dataset.slot || ''), tempSuffix());
    });
  }

  function tx(temp) {
    var t = Math.max(TEMP_MIN, Math.min(TEMP_MAX, temp));
    return (t - TEMP_MIN) / (TEMP_MAX - TEMP_MIN) * 1000;
  }
  function ty(boost) {
    var b = Math.max(0, Math.min(100, boost));
    return 300 - b / 100 * 300;
  }
  function invX(x) { return TEMP_MIN + x / 1000 * (TEMP_MAX - TEMP_MIN); }
  function invY(y) { return (300 - y) / 300 * 100; }

  /* ---------- 曲线 ---------- */
  function loadCurveFromPresets(presets, name) {
    var p = (presets || []).filter(function (x) { return x.name === name; })[0];
    if (!p || !p.points || p.points.length < 2) return;
    curvePoints = p.points.map(function (pair) { return { t: pair[0], b: pair[1] }; });
    drawCurve();
  }

  var pointEls = []; /* 控制点 circle 复用池，避免每次 innerHTML 重建 */
  function drawCurve() {
    var pts = curvePoints.slice().sort(function (a, b) { return a.t - b.t; });
    if (!pts.length) return;
    var d = pts.map(function (p, i) {
      return (i ? 'L' : 'M') + tx(p.t).toFixed(1) + ' ' + ty(p.b).toFixed(1);
    }).join(' ');
    setAttr(E.curvePath, 'curvePath', 'd', d);
    setAttr(E.curveArea, 'curveArea', 'd', d + ' L1000 300 L0 300 Z');

    var group = E.pointGroup;
    /* 数量变化时增删节点；拖动时只改属性，不触碰 DOM 结构 */
    while (pointEls.length < pts.length) {
      var c = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
      group.appendChild(c);
      pointEls.push(c);
    }
    while (pointEls.length > pts.length) {
      group.removeChild(pointEls.pop());
    }
    pts.forEach(function (p, i) {
      var idx = curvePoints.indexOf(p);
      var c = pointEls[i];
      var isDrag = dragging === idx;
      setAttr(c, 'p' + i, 'cx', tx(p.t).toFixed(1));
      setAttr(c, 'p' + i, 'cy', ty(p.b).toFixed(1));
      /* r 固定，放大交给 CSS transform：避免拖动时写入几何属性触发重绘 */
      setAttr(c, 'p' + i, 'r', 7);
      var cls = 'ctrl-point' + (isDrag ? ' dragging' : '');
      if (c.getAttribute('class') !== cls) c.setAttribute('class', cls);
      if (c.dataset.idx !== String(idx)) c.dataset.idx = idx;
    });
  }
  /* mousemove 可能高达 120Hz，合并到每帧一次绘制 */
  function scheduleCurveDraw() {
    if (pendingCurveDraw) return;
    pendingCurveDraw = true;
    requestAnimationFrame(function () {
      pendingCurveDraw = false;
      drawCurve();
    });
  }

  function persistCurve() {
    return AF.call('setActivePreset', { preset: currentPresetDict() }).catch(toastErr);
  }

  function currentPresetDict() {
    return {
      name: activeName || '自定义',
      useCurve: true,
      fixedBoost: 0,
      powerRaw: -1,
      gmode: -1,
      points: curvePoints.map(function (p) { return [p.t, p.b]; })
    };
  }

  function initCurveEvents() {
    var stage = $('curveStage');

    /* mousemove 可达 120Hz，每拍读 getBoundingClientRect 会强制同步布局。
       绘图区在拖动期间位置固定，按下时读一次即可。 */
    function localPoint(e) {
      var r = stageRect || (stageRect = stage.getBoundingClientRect());
      return { x: (e.clientX - r.left) / r.width * 1000, y: (e.clientY - r.top) / r.height * 300 };
    }
    /* 温度按整摄氏度量化时 1°C ≈ 10px，控制点一格一格跳，手感就是"卡"。
       拖动期间保留 0.1 精度（约 1px），松手后再由引擎按浮点插值。 */
    function round1(v) { return Math.round(v * 10) / 10; }

    stage.addEventListener('mousedown', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (!c) return;
      dragging = parseInt(c.dataset.idx, 10);
      stageRect = stage.getBoundingClientRect();
      stage.classList.add('dragging');
      drawCurve();
      e.preventDefault();
    });

    window.addEventListener('mousemove', function (e) {
      if (dragging < 0) return;
      var p = localPoint(e);
      curvePoints[dragging].t = Math.max(TEMP_MIN, Math.min(TEMP_MAX, round1(invX(p.x))));
      curvePoints[dragging].b = Math.max(0, Math.min(100, round1(invY(p.y))));
      scheduleCurveDraw();
    });

    function endDrag() {
      if (dragging < 0) return;
      dragging = -1;
      stageRect = null;
      stage.classList.remove('dragging');
      drawCurve();
      persistCurve();
      toast(L('曲线已更新，点「立即应用」生效'));
    }
    window.addEventListener('mouseup', endDrag);
    /* 鼠标移出窗口再松开时 window 收不到 mouseup，会卡在拖动态 */
    window.addEventListener('blur', endDrag);

    stage.addEventListener('dblclick', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (c) return;
      var p = localPoint(e);
      curvePoints.push({ t: Math.round(invX(p.x)), b: Math.round(invY(p.y)) });
      drawCurve();
      persistCurve();
      toast(L('曲线已更新，点「立即应用」生效'));
    });

    stage.addEventListener('contextmenu', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (!c) return;
      e.preventDefault();
      if (curvePoints.length <= 2) { toast(L('至少保留两个控制点')); return; }
      curvePoints.splice(parseInt(c.dataset.idx, 10), 1);
      drawCurve();
      persistCurve();
      toast(L('曲线已更新，点「立即应用」生效'));
    });
  }

  /* ---------- 渲染预设 ---------- */
  function renderPresets(presets, active) {
    var list = $('presetList');
    var sig = presets.map(function (p) { return p.name; }).join('|') + '::' + active;
    if (list.dataset.sig === sig) return;
    list.dataset.sig = sig;

    list.innerHTML = '';
    presets.forEach(function (p) {
      var row = document.createElement('div');
      row.className = 'row preset-row' + (p.name === active ? ' selected' : '');
      var mode = p.useCurve ? '温度曲线' : '固定 ' + p.fixedBoost + '%';
      IH(row,
        '<div class="row-main"><div class="row-label">' + esc(p.name) + '</div>' +
        '<div class="row-sub">' + mode + ' · ' + p.points.length + ' 个控制点</div></div>' +
        '<div class="preset-data"><span>模式 <b>' + (p.powerRaw >= 0 ? '0x' + p.powerRaw.toString(16).toUpperCase() : '保持') +
        '</b></span><span>G 模式 <b>' + (p.gmode === 1 ? '开' : p.gmode === 0 ? '关' : '保持') + '</b></span></div>' +
        '<div class="btn-group">' +
        '<button class="btn" data-act="load" data-name="' + esc(p.name) + '">载入</button>' +
        '<button class="btn danger" data-act="del" data-name="' + esc(p.name) + '">删除</button>' +
        '</div>' +
        '<div class="row-check">✓</div>');
      list.appendChild(row);
    });
  }

  function renderModes(powers, current) {
    var box = $('modeList');
    box.innerHTML = '';
    powers.forEach(function (raw) {
      var row = document.createElement('button');
      row.className = 'row row-btn' + (raw === current ? ' selected' : '');
      row.dataset.raw = raw;
      var hex = '0x' + raw.toString(16).toUpperCase().padStart(2, '0');
      IH(row, '<span class="mode-hex">' + hex + '</span>' +
        '<span class="row-main"><span class="row-label">' + esc(powerName(raw)) + '</span></span>' +
        '<span class="row-check">✓</span>');
      row.addEventListener('click', function () {
        AF.call('setPower', { raw: raw })
          .then(function () {
            var running = AF.lastState && AF.lastState.running;
            toast('已切到 ' + hex + (running
              ? L('，曲线运行中，下一拍补发 boost')
              : L('，曲线未运行，请到控制台设定档位')));
          })
          .catch(toastErr);
      });
      box.appendChild(row);
    });
    if (!powers.length) IH(box,
      '<div class="row"><div class="row-main"><div class="row-sub">读取模式表失败。</div></div></div>');
  }

  function esc(s) {
    return String(s).replace(/[&<>"]/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c];
    });
  }

  /* ---------- 导航 ---------- */
  var navBtns = [], viewEls = [];
  /* 窗口标题由工具栏承载（macOS 的做法），不再在内容区放大字标题 */
  function setWindowTitle(zh) {
    var el = $('tbTitle');
    if (!el || !zh) return;
    el.textContent = L(zh);
    var n = el.firstChild;
    if (n && n.nodeType === 3) n.__afZh = zh;
  }
  function initNav() {
    navBtns = [].slice.call(document.querySelectorAll('.nav-item'));
    viewEls = [].slice.call(document.querySelectorAll('.view'));
    var cur = document.querySelector('.nav-item.active');
    if (cur) setWindowTitle(cur.dataset.title);
    navBtns.forEach(function (btn) {
      btn.addEventListener('click', function () {
        for (var i = 0; i < navBtns.length; i++) navBtns[i].classList.remove('active');
        for (var j = 0; j < viewEls.length; j++) viewEls[j].classList.remove('active');
        btn.classList.add('active');
        $('view-' + btn.dataset.view).classList.add('active');
        setWindowTitle(btn.dataset.title);
        E.main.scrollTop = 0;
      });
    });
  }

  /* ---------- 事件绑定 ---------- */
  function initEvents() {
    $('btnEngine').addEventListener('click', function () {
      var running = AF.lastState && AF.lastState.running;
      AF.call('engine', { op: running ? 'stop' : 'start' })
        .then(function () { toast(L(running ? '曲线已停用' : '曲线已启用')); })
        .catch(toastErr);
    });

    document.querySelectorAll('.step').forEach(function (st) {
      st.addEventListener('click', function () {
        var pct = parseInt(st.dataset.pct, 10);
        AF.call('setBoost', { index: -1, pct: pct })
          .then(function (r) {
            /* 原生层会先停曲线再下发，避免下一拍覆盖；这里给出明确反馈 */
            if (r && r.data && r.data.curveStopped) {
              toast(L('已切到手动档位，曲线已停用'));
            } else {
              toast(L('已下发 ') + pct + L('% 到两个风扇'));
            }
          })
          .catch(toastErr);
      });
    });

    $('btnCurveApply').addEventListener('click', function () {
      AF.call('engine', { op: 'apply' }).then(function () { toast(L('曲线已应用')); }).catch(toastErr);
    });

    $('btnPresetFromCurve').addEventListener('click', function () {
      showPresetPicker(function (name) {
        AF.call('activatePreset', { name: name }).then(function () { toast(L('已载入 ') + name); }).catch(toastErr);
      });
    });

    $('btnPresetReveal').addEventListener('click', function () {
      AF.call('revealConfig').catch(toastErr);
    });

    $('btnPresetReset').addEventListener('click', function () {
      if (!window.confirm(L('恢复内置预设？当前自定义预设会被覆盖。'))) return;
      AF.call('resetPresets').then(function () { toast(L('已恢复内置预设')); }).catch(toastErr);
    });

    $('presetList').addEventListener('click', function (e) {
      var b = e.target.closest('button[data-act]');
      if (!b) return;
      var name = b.dataset.name;
      if (b.dataset.act === 'load') {
        AF.call('activatePreset', { name: name }).then(function () { toast(L('已载入 ') + name); }).catch(toastErr);
      } else {
        if (!window.confirm(L('删除预设「') + name + L('」？'))) return;
        AF.call('deletePreset', { name: name }).then(function () { toast(L('已删除')); }).catch(toastErr);
      }
    });

    E.gmodeSwitches.forEach(function (sw) {
      sw.addEventListener('click', function () {
        var on = !sw.classList.contains('on');
        AF.call('setGMode', { on: on ? 1 : 0 })
          .then(function () { toast(L(on ? 'G 模式已开启' : 'G 模式已关闭')); })
          .catch(toastErr);
      });
    });

    $('btnEngineStop').addEventListener('click', function () {
      AF.call('engine', { op: 'stop' }).then(function () { toast(L('曲线已停用')); }).catch(toastErr);
    });

    $('btnRestoreBios').addEventListener('click', function () {
      if (!window.confirm(L('恢复 BIOS 控制？boost 将归 0。'))) return;
      AF.call('restoreBios').then(function () { toast(L('已交还 BIOS 控制')); }).catch(toastErr);
    });

    $('rawRun').addEventListener('click', function () {
      var args = {
        com: parseNum($('rawCom').value), sub: parseNum($('rawSub').value),
        a1: parseNum($('rawA1').value), a2: parseNum($('rawA2').value)
      };
      /* 写命令直接作用 EC：执行前明确告知目标，防止误操作风扇停转 */
      var isWrite = args.com === 0x15;
      var warn = (isWrite ? L('这是写入命令，将直接改变硬件状态。确定执行？') : L('确定向 EC 发送此命令？'));
      if (!window.confirm(warn)) return;
      AF.call('raw', args).then(function (r) {
        $('rawResult').innerHTML = 'WMAX(0x' + args.com.toString(16) + ', 0x' + args.sub.toString(16) +
          ', 0x' + args.a1.toString(16) + ', 0x' + args.a2.toString(16) + ') = <b>' +
          r.data.value + ' (' + r.data.hex + ')</b>';
      }).catch(toastErr);
    });

    $('paramInterval').addEventListener('input', function () {
      var v = parseFloat(this.value);
      $('outInterval').textContent = v.toFixed(1) + 's';
      $('annotInterval').textContent = v.toFixed(1);
      AF.call('setEngineParams', { interval: v }).catch(function () {});
    });
    $('paramStep').addEventListener('input', function () {
      var v = parseInt(this.value, 10);
      $('outStep').textContent = v + '%';
      $('annotStep').textContent = v;
      AF.call('setEngineParams', { maxStep: v }).catch(function () {});
    });

    $('btnRecheck').addEventListener('click', function () { loadDriverStatus(true); });

    /* 必须限定 #langSwitch：温度来源按钮也用 .lang-opt，误绑会在切换温度来源时把语言强切回中文 */
    document.querySelectorAll('#langSwitch .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var lang = b.dataset.lang === 'en' ? 'en' : 'zh';
        AF.call('setLanguage', { language: lang })
          .then(function () { applyLanguage(lang); })
          .catch(toastErr);
      });
    });

    $('swLaunch').addEventListener('click', function () {
      var on = !$('swLaunch').classList.contains('on');
      AF.call('setLaunchAtLogin', { on: on })
        .then(function (r) {
          renderAppSettings(r.data);
          toast(L(on ? '已开启开机自启' : '已关闭开机自启'));
        }).catch(toastErr);
    });

    $('swMinimized').addEventListener('click', function () {
      var on = !$('swMinimized').classList.contains('on');
      AF.call('setStartMinimized', { on: on })
        .then(function (r) {
          renderAppSettings(r.data);
          toast(L(on ? '已开启启动最小化' : '已关闭启动最小化'));
        }).catch(toastErr);
    });

    document.querySelectorAll('#tempSourceSwitch .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var src = parseInt(b.dataset.source, 10);
        AF.call('setMenuTempSource', { source: src })
          .then(function (r) {
            renderAppSettings(r.data);
            toast(L('状态栏温度已切换'));
          }).catch(toastErr);
      });
    });

    /* 温度单位切换：只改显示层，内部温度/曲线/阈值保持摄氏度 */
    (E.tempUnitBtns || []).forEach(function (b) {
      b.addEventListener('click', function () {
        var u = parseInt(b.dataset.unit, 10) === 1 ? 1 : 0;
        AF.call('setTempUnit', { unit: u })
          .then(function (r) {
            renderAppSettings(r.data);
            if (AF.lastState) renderState(AF.lastState);
            toast(L(u === 1 ? '已切换为华氏度' : '已切换为摄氏度'));
          }).catch(toastErr);
      });
    });

    document.addEventListener('afstatus', function (e) {
      setStatus(e.detail.text, e.detail.warn);
    });
  }

  function parseNum(s) {
    var v = parseInt(s, 0);
    return isNaN(v) ? 0 : v;
  }

  function showPresetPicker(cb) {
    var s = AF.lastState || {};
    var names = (s.presets || []).map(function (p) { return p.name; });
    var name = window.prompt(L('输入预设名称：\n已有：') + names.join(' / '), L(s.activeName || '自定义'));
    if (name) cb(name);
  }

  /* ---------- 驱动状态 ---------- */
  function setFlag(id, on) {
    var el = $(id);
    LZ(el, on ? '是' : '否');
    el.classList.toggle('ok', !!on);
    el.classList.toggle('warn', !on);
  }

  function renderDriverStatus(d) {
    if (!d) return;
    var good = !!d.compatible;
    var badge = $('bindBadge');
    LZ(badge, good ? '版本匹配' : '版本不匹配');
    badge.className = 'ver-badge ' + (good ? 'ok' : 'warn');

    LZ($('setAppVer'), 'v' + (d.appVersion || '--'));
    LZ($('setKextVer'), d.kextVersion ? 'v' + d.kextVersion : '—');
    LZ($('setReqVer'), 'v' + (d.requiredVersion || '--'));
    LZ($('footKextVer'), d.kextVersion ? 'v' + d.kextVersion : 'v?');
    LZ($('footAppVer'), 'v' + (d.appVersion || '?'));

    var hint = '驱动已就绪，可以正常使用。';
    if (!d.installed) hint = '驱动未安装：请先安装随附的 AlienFan.kext。';
    else if (!d.loaded) hint = '驱动已安装但内核未加载：重启或批准系统扩展后重试。';
    else if (!d.compatible) hint = '驱动版本过低或不兼容：请使用与本软件一同发布的驱动。';
    LZ($('bindHint'), hint);
    $('bindHint').className = 'set-hint ' + (good ? 'ok' : 'warn');

    setFlag('stInstalled', d.installed);
    setFlag('stLoaded', d.loaded);
    setFlag('stReady', d.readyInstances > 0);
    setFlag('stClient', d.userClient);

    LZ($('stRole'), d.role || '未知');
    LZ($('stDevice'), d.device || '—');
    LZ($('stSysid'), d.systemId >= 0 ? '0x' + (d.systemId >>> 0).toString(16).toUpperCase() : '—');
    LZ($('stCounts'), d.fanCount + ' / ' + d.sensorCount + ' / ' + d.powerCount);
    LZ($('stLive'), (d.boost >= 0 ? d.boost + '%' : '—') + ' / 0x' +
       ((d.mode >>> 0) & 0xff).toString(16).toUpperCase().padStart(2, '0'));
    LZ($('stDiag'), d.diag || '—');
    LZ($('repoUrl'), REPO_URL);
  }

  function loadDriverStatus(notify) {
    return AF.call('getDriverStatus').then(function (r) {
      driverStatus = r.data || {};
      renderDriverStatus(driverStatus);
      if (notify) toast(L('重新检测完成'));
    }).catch(function (e) {
      LZ($('bindHint'), '读取驱动诊断信息失败。');
      $('bindHint').className = 'set-hint warn';
      LZ($('bindBadge'), '失败');
      $('bindBadge').className = 'ver-badge warn';
      if (notify) toastErr(e);
    });
  }

  function syncLangButtons(lang) {
    document.querySelectorAll('#langSwitch .lang-opt').forEach(function (b) {
      b.classList.toggle('active', b.dataset.lang === lang);
    });
  }

  function applyLanguage(lang) {
    window.I18N.set(lang);
    syncLangButtons(lang);
    paintStatus();
    if (driverStatus) renderDriverStatus(driverStatus);
    /* 动态文本走脏值表，切换语言后必须清表并用最新 state 重写 */
    invalidateTextCache();
  }

  /* ---------- 状态条与提示 ---------- */
  var statusRenderer = null;
  function paintStatus() {
    if (!statusRenderer) return;
    var r = statusRenderer();
    $('statusText').textContent = r.text;
    $('statusbar').classList.toggle('warn', !!r.warn);
  }
  function setStatus(text, warn) {
    statusRenderer = function () { return { text: L(text), warn: !!warn }; };
    paintStatus();
  }
  function statusFromState(s) {
    statusRenderer = function () {
      return {
        text: s.connected
          ? L('已连接 · ') + s.info.fans + L(' 风扇 · ') + s.info.sensors +
            L(' 传感器 · ') + s.info.powers + L(' 档模式')
          : L(s.error || '驱动未连接'),
        warn: !s.connected
      };
    };
    paintStatus();
  }

  var toastTimer = null;
  function toast(text) {
    var el = $('toast');
    el.textContent = text;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { el.classList.remove('show'); }, 2200);
  }
  function toastErr(e) { toast(L('错误：') + L(e.message || '调用失败')); }

  /* ---------- 入场序列 ---------- */
  function revealAll() {
    var groups = document.querySelectorAll('.reveal');
    groups.forEach(function (el, i) {
      setTimeout(function () { el.classList.add('in'); }, 60 * (i % 6));
    });
  }

  /* ---------- 启动 ---------- */
  function cacheDom() {
    var ids = [
      'swLaunch', 'swMinimized', 'connPill', 'connText', 'btnEngine', 'engineCenter',
      'engineStateText', 'engineMemText', 'topTemp', 'tModeName', 'tModeHex', 'tTarget',
      'levelCurrent', 'cursorLine', 'cursorDot', 'roTemp', 'roBoost', 'curvePath',
      'tTargetVal',
      'cpuPct', 'cpuArc', 'cpuFreqTag', 'cpuFreqBadge', 'cpuUsage',
      'memPct', 'memArc', 'memGBTag', 'memUsed',
      'cpuSpark', 'cpuSparkLine', 'cpuSparkArea', 'memSpark', 'memSparkLine', 'memSparkArea',
      'curveArea', 'pointGroup', 'modeList', 'main', 'presetList'
    ];
    [0, 1].forEach(function (i) {
      ids.push('g' + i + 'rpm', 'g' + i + 'boost', 'g' + i + 'max', 'g' + i + 'arc', 'g' + i + 'pct');
      ids.push('temp' + i, 't' + i, 't' + i + 'v');
    });
    ids.forEach(function (id) { E[id] = $(id); });
    E.steps = [].slice.call(document.querySelectorAll('.step'));
    E.gmodeSwitches = [].slice.call(document.querySelectorAll('.gmode-switch'));
    E.levels = document.querySelector('.levels');
    E.tempSrcBtns = [].slice.call(document.querySelectorAll('#tempSourceSwitch .lang-opt'));
    E.tempUnitBtns = [].slice.call(document.querySelectorAll('#tempUnitSwitch .lang-opt'));
    E.xAxisNums = [].slice.call(document.querySelectorAll('.curve-xaxis .tick-num'));
    E.xAxisUnitEls = [].slice.call(document.querySelectorAll('.curve-xaxis .tick-unit'));
    E.tempUnits = [].slice.call(document.querySelectorAll('.stat-value .temp-unit'));
    E.curveRange = $('curveRange');
  }

  function init() {
    cacheDom();
    initNav();
    initCurveEvents();
    initEvents();
    AF.onState(renderState);
    AF.whenReady(function () {
      var s = AF.lastState;
      var lang = (s && s.language === 'en') ? 'en' : 'zh';
      window.I18N.set(lang);
      syncLangButtons(lang);
      loadDriverStatus(false);
      if (s) {
        statusFromState(s);
        $('paramInterval').value = s.interval;
        $('paramStep').value = s.maxStep;
        $('outInterval').textContent = Number(s.interval).toFixed(1) + 's';
        $('outStep').textContent = s.maxStep + '%';
        $('annotInterval').textContent = Number(s.interval).toFixed(1);
        $('annotStep').textContent = s.maxStep;
        loadCurveFromPresets(s.presets, s.activeName);
      }
      revealAll();
    });
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
