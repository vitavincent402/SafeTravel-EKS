/* 첫 화면: 로그인돼 있으면 역할에 맞는 화면으로 보내고, 아니면 로그인 버튼을 보여 준다.
 * 체험 모드에서는 Cognito 대신 "여행자로 / 보호자로 체험" 버튼을 보여 준다. */
(function () {
    "use strict";
    var api = window.keeperApi, el = window.kp.el, area = window.kp.$("loginArea");

    function button(text, cls, onClick) {
        var b = el("button", cls, text);
        b.type = "button";
        b.addEventListener("click", onClick);
        area.appendChild(b);
    }

    function showLogin() {
        area.textContent = "";
        if (api.isMock()) {
            button("여행자로 체험하기", "btn white lg", function () { api.login("user"); });
            button("보호자로 체험하기", "btn ghost lg", function () { api.login("guardian"); });
            window.kp.$("loginMsg").textContent = "로그인 설정이 아직 없어 체험 모드로 열려요.";
        } else {
            button("로그인하고 시작하기", "btn white lg", function () { api.login(); });
            confirmAgain();
        }
    }

    /* 탈퇴 본인 확인 중 로그아웃하고 돌아온 경우: 바로 로그인 화면으로 (비밀번호 다시 입력) */
    if (window.stAuth && window.stAuth.resumeReauth()) { return; }
    /* 가입 인증 메일을 놓친 사람: 다시 가입하면 "이미 존재", 로그인하면 "인증되지 않음"으로 막힌다(11/30 실서버).
     * 클래식 화면의 /confirm은 직접 열면 오류가 나서, 이 화면에서 인증 번호 재전송 → 입력까지 하고 로그인으로 보낸다. */
    function confirmAgain() {
        var box = el("div", "confirm-again");
        var open = el("button", "linkbtn", "가입 인증 메일을 못 받으셨나요? 인증 다시 하기");
        open.type = "button";
        box.appendChild(open);
        var form = el("form", "confirm-form");
        form.hidden = true;
        var email = el("input");
        email.type = "email"; email.required = true; email.maxLength = 254; email.placeholder = "가입한 이메일"; email.autocomplete = "email";
        email.setAttribute("aria-label", "가입한 이메일");
        var code = el("input");
        code.type = "text"; code.inputMode = "numeric"; code.maxLength = 6; code.placeholder = "인증 번호 6자리"; code.autocomplete = "one-time-code";
        code.setAttribute("aria-label", "인증 번호 6자리");
        code.hidden = true;
        var go = el("button", "btn white", "인증 번호 보내기");
        go.type = "submit";
        var hint = el("p", "confirm-hint", "가입한 이메일로 6자리 인증 번호를 다시 보내요.");
        hint.setAttribute("role", "status");
        form.appendChild(email); form.appendChild(code); form.appendChild(go); form.appendChild(hint);
        box.appendChild(form);
        var step = "email";

        function msg(e) {
            var t = e && e.message;
            if (t === "CodeMismatchException") { return "인증 번호가 맞지 않아요. 메일의 번호를 다시 확인해 주세요."; }
            if (t === "ExpiredCodeException") { return "인증 번호가 만료됐어요. 이메일을 다시 넣고 새 번호를 받아 주세요."; }
            if (t === "LimitExceededException" || t === "TooManyRequestsException") { return "요청이 너무 많아요. 잠시 뒤에 다시 해 주세요."; }
            if (t === "InvalidParameterException" || t === "NotAuthorizedException") { return "이미 인증된 계정일 수 있어요. 로그인해 보세요."; }
            return "지금은 처리하지 못했어요. 잠시 뒤에 다시 해 주세요.";
        }
        function busy(on, label) { go.disabled = on; go.textContent = label; }

        open.addEventListener("click", function () { form.hidden = !form.hidden; if (!form.hidden) { email.focus(); } });
        form.addEventListener("submit", function (ev) {
            ev.preventDefault();
            var addr = email.value.trim();
            if (!addr) { return; }
            if (step === "email") {
                busy(true, "보내는 중…");
                window.stAuth.resendConfirm(addr).then(function () {
                    step = "code";
                    email.readOnly = true;
                    code.hidden = false; code.required = true; code.focus();
                    busy(false, "인증하기");
                    /* 없는 이메일이어도 같은 안내 (가입 여부를 드러내지 않음) */
                    hint.textContent = "메일(스팸함도)로 온 6자리 번호를 넣어 주세요. 몇 분 걸릴 수 있어요.";
                }, function (e) { busy(false, "인증 번호 보내기"); hint.textContent = msg(e); });
                return;
            }
            var c = code.value.replace(/\s/g, "");
            if (!/^\d{6}$/.test(c)) { hint.textContent = "6자리 숫자를 넣어 주세요."; return; }
            busy(true, "확인 중…");
            window.stAuth.confirmSignUp(addr, c).then(function () {
                hint.textContent = "인증됐어요. 로그인 화면으로 이동해요.";
                setTimeout(function () { api.login(); }, 1200);
            }, function (e) {
                busy(false, "인증하기");
                hint.textContent = msg(e);
                if (e && e.message === "ExpiredCodeException") { step = "email"; email.readOnly = false; code.hidden = true; code.required = false; code.value = ""; busy(false, "인증 번호 보내기"); }
            });
        });
        area.parentNode.insertBefore(box, area.nextSibling);
    }

    if (!api.isLoggedIn()) { showLogin(); return; }

    api.call("GET", "/api/me").then(function (r) {
        if (r.ok && r.data && r.data.role === "guardian") { location.replace("/guardian.html"); }
        else if (r.ok && r.data) { location.replace("/traveler.html"); }
        else { showLogin(); }
    }, showLogin);
})();
