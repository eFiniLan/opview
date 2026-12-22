"""opview 3D 車道 / 轉彎畫面離線模擬（v2.0.13，2026-11-24）

Python 移植 lib/selfdrive/ui/onroad/lane_model_view.dart 裡轉彎相關的部分（簡化版：車道線用二次擬合、
路口判斷只看方向燈與路徑、不畫目標車輛），用重播檔（.opreplay）逐幀畫出來，交給 App 之前先檢查轉彎畫面。

  pip install numpy pillow
  python simulate_lane_view.py <檔案.opreplay> <開始秒> <結束秒> <每幾秒一張> <輸出.png>

輸出是一張格狀圖（每格一個時間點，上方文字：時間、車速、方向盤、方向燈、有沒有車道線、轉彎通道、接著畫的車道、攝影機落後角度）。
和 App 的差異：車道線沒有 App 的穩定化（[_LaneStability]、[_settleLine]），只用信心度遲滯；沒有號誌路口偵測（signalAhead）。"""
import math, pickle, bisect, sys
from PIL import Image, ImageDraw

R2C = 1.52
def wrap(a): return (a + math.pi) % (2 * math.pi) - math.pi
def interp(x, xs, ys):
    n = min(len(xs), len(ys))
    if n == 0: return 0.0
    if x <= xs[0]: return ys[0]
    for i in range(1, n):
        if x <= xs[i]:
            t = (x - xs[i-1]) / max(1e-6, xs[i] - xs[i-1]); return ys[i-1] + (ys[i] - ys[i-1]) * t
    return ys[n-1]

# ---------- camera ----------
def lane_compress(d):
    x = (d - 20) / 4.0
    soft = x * 4 if x > 20 else 4 * math.log(1 + math.exp(x))
    return d - .4 * soft

class Cam:
    def __init__(s, W, H, yaw=0.0):
        back, height, pitch, hor, ego = 18.0, 8.0, .36, .18, .88
        sp, cp = math.sin(pitch), math.cos(pitch)
        rx, rz = back - 4.4, -height
        depth = rx * cp - rz * sp; up = rx * sp + rz * cp
        span = -up / depth + math.tan(pitch)
        f = min((ego - hor) * H / span, W * 2.4)
        s.back, s.h, s.pitch, s.f, s.cx, s.cy = back, height, pitch, f, W / 2, hor * H + f * math.tan(pitch)
        s.yaw = yaw; s.near = -(back - 4)
    def project(s, d, y, z=0.0):
        if s.yaw:
            dd = d + 2.2; c, sn = math.cos(s.yaw), math.sin(s.yaw)
            d, y = -2.2 + dd * c - y * sn, dd * sn + y * c
        sp, cp = math.sin(s.pitch), math.cos(s.pitch)
        rx = lane_compress(d) + s.back; rz = z - s.h
        depth = rx * cp - rz * sp
        if depth < .5: return None
        up = rx * sp + rz * cp
        return (s.cx + s.f * y / depth, s.cy - s.f * up / depth)

# ---------- pose ----------
class Pose:
    def __init__(s, x=0., y=0., h=0.): s.x, s.y, s.h = x, y, h
    def copy(s): return Pose(s.x, s.y, s.h)
    def to_world(s, d, yy):
        c, sn = math.cos(s.h), math.sin(s.h); return (s.x + d * c - yy * sn, s.y + d * sn + yy * c)
    def to_local(s, wx, wy):
        c, sn = math.cos(s.h), math.sin(s.h); dx, dy = wx - s.x, wy - s.y
        return (dx * c + dy * sn, -dx * sn + dy * c)
    def step(s, v, w, dt):
        hm = s.h + w * dt / 2; s.x += v * dt * math.cos(hm); s.y += v * dt * math.sin(hm); s.h += w * dt

# ---------- path ----------
def path_polyline(xs, ys, maxLen=90):
    out = []; L = 0
    for x, y in zip(xs, ys):
        p = (x - R2C, y)
        if out:
            L += math.dist(p, out[-1])
            if L > maxLen: break
        out.append(p)
    return out

def turn_point(pl, deg, right=None, maxD=40):
    if len(pl) < 2: return None
    lim = math.radians(deg); a = pl[0]
    for b in pl[1:]:
        dd, dy = b[0] - a[0], b[1] - a[1]
        if dd * dd + dy * dy < 2.25: continue
        if a[0] > maxD: return None
        h = math.atan2(dy, dd)
        if (right is not False and h >= lim) or (right is not True and h <= -lim): return a[0]
        a = b
    return None

def resample(pts, start, step):
    out = [pts[start]]; cx, cy = pts[start]; i = start + 1; need = step
    while i < len(pts):
        bx, by = pts[i]; l = math.hypot(bx - cx, by - cy)
        if l >= need and l > 1e-9:
            cx += (bx - cx) * need / l; cy += (by - cy) * need / l; out.append((cx, cy)); need = step
        else:
            need -= l; cx, cy = bx, by; i += 1
    return out

def smooth_path_shape(pts, win=4):
    if len(pts) < 3: return pts
    rs = resample(pts, 0, 1.0)
    if len(rs) < 4: return pts
    h = []
    for i in range(1, len(rs)):
        a = math.atan2(rs[i][1] - rs[i-1][1], rs[i][0] - rs[i-1][0]); h.append(a if not h else h[-1] + wrap(a - h[-1]))
    sm = h
    for _ in range(2):
        sm = [sum(sm[max(0, i-win):min(len(sm)-1, i+win)+1]) / (min(len(sm)-1, i+win) - max(0, i-win) + 1) for i in range(len(sm))]
    for i in range(1, len(sm)): sm[i] = sm[i-1] + max(-.25, min(.25, sm[i] - sm[i-1]))
    out = [rs[0]]
    for a in sm:
        x, y = out[-1]; out.append((x + math.cos(a), y + math.sin(a)))
    return out

class CurveFrame:
    def __init__(s, pts):
        s.pts = pts; s.arc = [pts[0][0]]; segN = []
        for i in range(1, len(pts)):
            dd, dy = pts[i][0] - pts[i-1][0], pts[i][1] - pts[i-1][1]; l = math.hypot(dd, dy)
            s.arc.append(s.arc[-1] + l); segN.append((-dy / l, dd / l))
        s.normals = []
        for i in range(len(pts)):
            a = segN[max(0, i-1)]; b = segN[min(len(segN)-1, i)]
            nd, ny = a[0] + b[0], a[1] + b[1]; l = math.hypot(nd, ny)
            s.normals.append((b if l < 1e-6 else (nd / l, ny / l)))
    @staticmethod
    def from_pl(pl):
        pts = []
        for p in pl:
            if not pts or (p[0]-pts[-1][0])**2 + (p[1]-pts[-1][1])**2 >= .25: pts.append(p)
        return CurveFrame(pts) if len(pts) >= 2 else None
    def map(s, sv, o):
        n = len(s.pts); arc = s.arc; pts = s.pts
        if sv <= arc[0] or sv >= arc[-1]:
            first = sv <= arc[0]; i0 = 0 if first else n - 2
            (ad, ay), (bd, by) = pts[i0], pts[i0+1]; l = arc[i0+1] - arc[i0]
            td, ty = (bd - ad) / l, (by - ay) / l; base = pts[0] if first else pts[-1]
            ds = sv - (arc[0] if first else arc[-1])
            return (base[0] + td * ds - ty * o, base[1] + ty * ds + td * o)
        i = 0
        while i < n - 2 and arc[i+1] < sv: i += 1
        t = (sv - arc[i]) / (arc[i+1] - arc[i])
        (ad, ay), (bd, by) = pts[i], pts[i+1]
        pd, py = ad + (bd - ad) * t, ay + (by - ay) * t
        nd = s.normals[i][0] + (s.normals[i+1][0] - s.normals[i][0]) * t
        ny = s.normals[i][1] + (s.normals[i+1][1] - s.normals[i][1]) * t
        l = math.hypot(nd, ny)
        if l > 1e-6: nd /= l; ny /= l
        return (pd + o * nd, py + o * ny)
    def min_radius(s):
        minR = math.inf; turn = 0.; i = 0; lastH = None; lastS = s.arc[0]
        for j in range(1, len(s.pts)):
            if s.arc[j] - s.arc[i] < 3 and j < len(s.pts) - 1: continue
            h = math.atan2(s.pts[j][1] - s.pts[i][1], s.pts[j][0] - s.pts[i][0]); sMid = (s.arc[i] + s.arc[j]) / 2
            if lastH is not None:
                dh = wrap(h - lastH); turn += dh
                if abs(dh) > 1e-3: minR = min(minR, (sMid - lastS) / abs(dh))
            lastH = h; lastS = sMid; i = j
        return minR, (1 if turn > .05 else -1 if turn < -.05 else 0)
    def s_at_turn(s, rad):
        h0 = None; i = 0
        for j in range(1, len(s.pts)):
            if s.arc[j] - s.arc[i] < 1.5: continue
            h = math.atan2(s.pts[j][1] - s.pts[i][1], s.pts[j][0] - s.pts[i][0])
            if h0 is None: h0 = h
            dh = abs(wrap(h - h0))
            if dh >= rad: return s.arc[i]
            i = j
        return s.arc[-1]

def route_from(raw):
    """車頭前方的路線：路徑形狀平滑後，從車頭（d = 0）開始，起點方向對齊車頭（前 6 m 內把起點的方向偏差慢慢收掉）"""
    pts = [p for p in raw if p[0] >= -.5] or raw
    sm = smooth_path_shape([(0.0, 0.0)] + [p for p in pts if p[0] > .5])
    if len(sm) < 3: return sm
    h = [math.atan2(sm[i][1] - sm[i-1][1], sm[i][0] - sm[i-1][0]) for i in range(1, len(sm))]
    for i in range(1, len(h)): h[i] = h[i-1] + wrap(h[i] - h[i-1])
    h0 = h[0]
    out = [(0.0, 0.0)]
    for i, a in enumerate(h):
        x = min(1., i / 6); w = x * x * (3 - 2 * x)
        a2 = a - h0 * (1 - w)
        px, py = out[-1]; out.append((px + math.cos(a2), py + math.sin(a2)))
    return out

# ---------- state ----------
class World:
    def __init__(s):
        s.pose = Pose(); s.camH = None; s.path = None; s.good = None; s.lastLines = None
        s.still = None; s.latch = False
        s.curve_on = False; s.curve_alpha = 0.; s.below = None; s.offsets = None
        s.junc_alpha = 0.; s.junc_last = None
        s.lineOn = [False] * 4; s.probS = [0.] * 4

def smooth_path_world(W, local, dt, step=1.5, tau=.35):
    if len(local) < 2: return local
    p = W.pose
    nw = resample([p.to_world(d, y) for d, y in local], 0, step)
    out = nw; prev = W.path
    if prev and len(prev) > 2 and dt > 0:
        bi, bd = 0, math.inf
        for i, q in enumerate(prev):
            d2 = (q[0] - nw[0][0])**2 + (q[1] - nw[0][1])**2
            if d2 < bd: bd, bi = d2, i
        if bd < 25:
            q = resample(prev, bi, step); a = 1 - math.exp(-dt / tau)
            out = [((q[k][0] + (nw[k][0] - q[k][0]) * a, q[k][1] + (nw[k][1] - q[k][1]) * a) if k < len(q) else nw[k]) for k in range(len(nw))]
            out[0] = nw[0]
    W.path = out
    return [p.to_local(x, y) for x, y in out]

def fit_line(xs, ys):
    pts = [(x - R2C, y) for x, y in zip(xs, ys) if x <= 60]
    if len(pts) < 3: return None
    import numpy as np
    a = np.polyfit([p[0] for p in pts], [p[1] for p in pts], 2)
    return lambda d: float(np.polyval(a, d))

def lanes(fr, W, laneW, center, dt):
    m = fr['m']; probs = m['laneLineProbs']; ll = m['laneLines']
    on = []
    for i in range(4):
        p = W.probS[i] = W.probS[i] + (probs[i] - W.probS[i]) * (1 - math.exp(-dt / .5)) if dt > 0 else probs[i]
        W.lineOn[i] = p >= .25 if W.lineOn[i] else p >= .35
        on.append(W.lineOn[i])
    L = [fit_line(ll[i]['x'], ll[i]['y']) if on[i] else None for i in range(4)]
    m1, m2 = L[1], L[2]
    fromModel = m1 is not None or m2 is not None
    if m1 and m2: l1, l2 = m1, m2
    elif m1: l1, l2 = m1, (lambda d: m1(d) + laneW)
    elif m2: l1, l2 = (lambda d: m2(d) - laneW), m2
    else: l1, l2 = (lambda d: center(d) - laneW / 2), (lambda d: center(d) + laneW / 2)
    l0 = L[0] if L[0] else (lambda d: l1(d) - laneW)
    l3 = L[3] if L[3] else (lambda d: l2(d) + laneW)
    return dict(l0=l0, l1=l1, l2=l2, l3=l3, fromModel=fromModel)

def capture(pose, ln):
    def freeze(f):
        ys = [f(-16 + 2 * i) for i in range(34)]
        def g(d):
            t = max(0., min(33., (d + 16) / 2)); i = min(int(t), 32); return ys[i] + (ys[i+1] - ys[i]) * (t - i)
        return g
    return (pose.copy(), dict(l0=freeze(ln['l0']), l1=freeze(ln['l1']), l2=freeze(ln['l2']), l3=freeze(ln['l3']), fromModel=ln['fromModel']))

# ---------- frame ----------
def render(fr, W, dt, t, Wd=430, Hd=560):
    st = fr; m = fr['m']; c = fr.get('c', {})
    v = c.get('vEgo', 0.); oz = m.get('orientationRate', {}).get('z') or [0.]
    W.pose.step(v, oz[0], dt)
    if v < .5: W.still = W.still if W.still is not None else t
    else: W.still = None
    # camera lag
    h = W.pose.h; ch = W.camH if W.camH is not None else h
    lag = wrap(h - ch); lag = 0.0; W.camH = h
    cam = Cam(Wd, Hd, lag)
    laneW = 3.6
    px, py = m['position']['x'], m['position']['y']
    center = lambda d: interp(max(0, d + R2C), px, py)
    ln = lanes(fr, W, laneW, center, dt)
    # junction (simplified): blinker + slow + (no lines or 30° turn)
    raw = path_polyline(px, py)
    blink = 0 if c.get('leftBlinker') == c.get('rightBlinker') else (1 if c.get('rightBlinker') else -1)
    slow = v < 12
    t30 = None if blink == 0 else turn_point(raw, 30, right=blink > 0, maxD=35)
    trig = slow and blink != 0 and ((not ln['fromModel']) or t30 is not None)
    sharp = slow and (turn_point(raw, 45, True, 30) is not None or turn_point(raw, 45, False, 30) is not None)
    if trig or sharp: W.junc_last = t
    jactive = W.junc_last is not None and t - W.junc_last < 1.5
    jn = jactive
    # curve
    pl = smooth_path_shape(smooth_path_world(W, raw, dt))
    turning = jn or (v < 7 and turn_point(pl, 15, maxD=35) is not None)
    still = turn_point(pl, 12, maxD=35) is not None
    if turning: W.curve_on = True; W.below = None
    elif W.curve_on and not still:
        if W.below is None: W.below = t
        if t - W.below >= 1: W.curve_on = False
    else: W.below = None
    if W.curve_alpha <= 0 and not W.curve_on:
        o = [ln[k](6) - center(6) for k in ('l0', 'l1', 'l2', 'l3')]
        ok = 2.4 <= o[2] - o[1] <= 4.6 and o[1] < .6 and o[2] > -.6 and o[0] <= o[1] and o[3] >= o[2]
        if ok: W.offsets = o if W.offsets is None else [W.offsets[i] + (o[i] - W.offsets[i]) * .3 for i in range(4)]
    W.curve_alpha = max(0., min(1., W.curve_alpha + (dt if W.curve_on else -dt) / .4))
    if W.curve_on and W.curve_alpha <= 0 and dt == 0: W.curve_alpha = .01
    bcv = None
    if W.curve_alpha > 0:
        fr_ = CurveFrame.from_pl(pl)
        if fr_:
            fixed = list(W.offsets or [-1.5 * laneW, -.5 * laneW, .5 * laneW, 1.5 * laneW])
            minR, d_ = fr_.min_radius()
            if d_ != 0 and math.isfinite(minR):
                lim = max(1., minR * .8)
                for i in range(4):
                    if d_ > 0 and fixed[i] > lim: fixed[i] = lim
                    if d_ < 0 and fixed[i] < -lim: fixed[i] = -lim
            sT = turn_point(pl, 10, maxD=60)
            sT = math.inf if sT is None else sT
            to = min(50., fr_.arc[-1], fr_.s_at_turn(math.radians(70)))
            if math.isfinite(sT): to = min(to, sT + 22)
            to = max(12., to)
            a = W.curve_alpha
            f1 = (lambda d: fixed[1]) if a >= 1 else (lambda d: a * fixed[1] + (1 - a) * (ln['l1'](d) - center(d)))
            f2 = (lambda d: fixed[2]) if a >= 1 else (lambda d: a * fixed[2] + (1 - a) * (ln['l2'](d) - center(d)))
            if math.isfinite(sT) and d_ != 0:
                bcv = dict(frame=fr_, f1=f1, f2=f2, alpha=a, sT=sT, to=to)
    # hold
    if ln['fromModel']:
        W.good = capture(W.pose, ln); W.lastLines = W.pose.copy(); W.latch = False
    elif W.still is not None and t - W.still >= 1:
        W.latch = True
    held = None
    if not ln['fromModel'] and W.latch and W.good and math.dist((W.good[0].x, W.good[0].y), (W.pose.x, W.pose.y)) < 45 and abs(wrap(W.pose.h - W.good[0].h)) < .5: held = W.good
    assume = (not ln['fromModel']) and W.latch and W.lastLines and math.dist((W.lastLines.x, W.lastLines.y), (W.pose.x, W.pose.y)) < 120
    # ---- draw ----
    img = Image.new('RGB', (Wd, Hd), (11, 16, 24)); dr = ImageDraw.Draw(img)
    parking = (not ln['fromModel']) and held is None and not assume
    turnA = 1.0 if parking else (bcv['alpha'] if bcv else 0.0)
    W.turnA = getattr(W, 'turnA', 0.)
    W.turnA += max(-dt / .3, min(dt / .3, turnA - W.turnA))
    ta = W.turnA
    layer = Image.new('RGBA', (Wd, Hd), (0, 0, 0, 0)); dl = ImageDraw.Draw(layer)
    if held:
        hp, hl = held
        def P(d, y):
            wx, wy = hp.to_world(d, y); ld, ly = W.pose.to_local(wx, wy); return cam.project(ld, ly)
        base = hl
    else:
        P = cam.project; base = ln
    ds = [cam.near + (i / 44) ** 1.5 * (50 - cam.near) for i in range(45)]
    def edge(f, off, to=50):
        return [q for d in ds if (q := P(min(d, to), f(min(d, to)) + off))]
    def line(drw, Pf, f, a, b, col=(233, 238, 245, 255), w=3):
        pts = []; d = a
        while d <= b:
            q = Pf(d, f(d))
            if q: pts.append(q)
            d += .5
        if len(pts) > 1: drw.line(pts, fill=col, width=w)
    if ta < .99 and not parking:
        lines = base['fromModel']
        L = edge(base['l0'] if lines else base['l1'], -.8 if lines else -.6)
        Rr = edge(base['l3'] if lines else base['l2'], .8 if lines else .6)
        if len(L) > 1 and len(Rr) > 1: dl.polygon(L + Rr[::-1], fill=(34, 43, 57, 255))
        eL = edge(base['l1'], 0); eR = edge(base['l2'], 0)
        if len(eL) > 1: dl.polygon(eL + eR[::-1], fill=(40, 70, 95, 255))
        if lines:
            for k in ('l0', 'l1', 'l2', 'l3'): line(dl, P, base[k], cam.near, 50)
        elif assume:
            for k in ('l1', 'l2'): line(dl, P, base[k], cam.near, 50, (150, 155, 160, 255), 2)
        import numpy as np
        A = np.array(layer).astype(float); A[:, :, 3] *= (1 - ta); layer = Image.fromarray(A.astype('uint8'))
        img.paste(layer, (0, 0), layer); dr = ImageDraw.Draw(img)
    if ta > .01:
        # 轉彎：只畫路線（平滑過的路徑，從車尾開始經過車身底下接到車頭前方、起點方向對齊車頭）
        pp = route_from(raw)
        if len(pp) > 2:
            fp = CurveFrame.from_pl(pp)
            def PC(sv, o):
                gd, gy = fp.map(sv, o); return cam.project(gd, gy)
            lanesKnown = (held[1] if held else ln)['fromModel'] or assume
            hw = 1.8 if lanesKnown else .95
            Lr = min(30., 10 + v * 3)
            ss = [-4.4 + x * .5 for x in range(int((Lr + 4.4) * 2) + 1)]
            l = [q for d in ss if (q := PC(d, -hw))]; r = [q for d in ss if (q := PC(d, hw))]
            lay = Image.new('RGBA', (Wd, Hd), (0, 0, 0, 0)); d2 = ImageDraw.Draw(lay)
            if len(l) > 1: d2.polygon(l + r[::-1], fill=(40, 70, 95, int(255 * ta * (1 if lanesKnown else .55))))
            if lanesKnown:
                d2.line(l, fill=(233, 238, 245, int(255 * ta)), width=3); d2.line(r, fill=(233, 238, 245, int(255 * ta)), width=3)
            img.paste(lay, (0, 0), lay); dr = ImageDraw.Draw(img)
    # ego car footprint
    car = [cam.project(d, y, z) for d, y, z in [(-4.4, -.9, 0), (-4.4, .9, 0), (0, .9, 0), (0, -.9, 0)]]
    if all(car): dr.polygon(car, fill=(220, 225, 235))
    roof = [cam.project(d, y, 1.42) for d, y in [(-3.4, -.74), (-3.4, .74), (-1.2, .74), (-1.2, -.74)]]
    if all(roof): dr.polygon(roof, fill=(240, 244, 250))
    dr.text((6, 6), f"t={t:.1f} v={v*3.6:.0f} st={c.get('steeringAngleDeg',0):.0f} {'L' if blink<0 else 'R' if blink>0 else ''} lines={int(ln['fromModel'])} turn={'Y' if bcv else '-'} held={'Y' if held else '-'} lag={math.degrees(lag):.0f}", fill=(255, 255, 0))
    return img

def run(frames, t0, t1, every=.5, cols=8, out='out.png'):
    W = World(); last = None; imgs = []; nxt = t0
    for fr in frames:
        t = fr['t']
        if t < t0 - 15: continue
        if t > t1: break
        dt = 0 if last is None else min(.2, t - last); last = t
        img = render(fr, W, dt, t)
        if t >= nxt: imgs.append(img); nxt += every
    rows = (len(imgs) + cols - 1) // cols
    G = Image.new('RGB', (cols * 430, rows * 560))
    for i, im in enumerate(imgs): G.paste(im, ((i % cols) * 430, (i // cols) * 560))
    G.save(out)
    return len(imgs)

def load_opreplay(path):
    import gzip, json, struct
    with open(path, 'rb') as f:
        magic = f.read(10); n = struct.unpack('<I', f.read(4))[0]
        idx = json.loads(gzip.decompress(f.read(n))); base = 14 + n
        if magic == b'OPREPLAY1\n': return idx['frames']
        frames = []
        for c in idx['chunks']:
            f.seek(base + c['o']); frames += json.loads(gzip.decompress(f.read(c['n'])))
        return frames

if __name__ == '__main__':
    frames = load_opreplay(sys.argv[1])
    a, b, ev, out = float(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
    print(run(frames, a, b, ev, out=out))
