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
     * 이메일을 받아 Cognito 인증 화면(/confirm)을 열어 주면, 거기서 코드 재전송 → 입력 → 로그인까지 이어진다. */
    function confirmAgain() {
        var box = el("div", "confirm-again");
        var open = el("button", "linkbtn", "가입 인증 메일을 못 받으셨나요? 인증 다시 하기");
        open.type = "button";
        box.appendChild(open);
        var form = el("form", "confirm-form");
        form.hidden = true;
        var input = el("input");
        input.type = "email"; input.required = true; input.maxLength = 254; input.placeholder = "가입한 이메일"; input.autocomplete = "email";
        input.setAttribute("aria-label", "가입한 이메일");
        var go = el("button", "btn white", "인증 화면 열기");
        go.type = "submit";
        form.appendChild(input);
        form.appendChild(go);
        form.appendChild(el("p", "confirm-hint", "다음 화면에서 '코드 재전송'을 누르고, 메일(스팸함도)로 온 6자리 번호를 넣으면 돼요."));
        box.appendChild(form);
        open.addEventListener("click", function () { form.hidden = !form.hidden; if (!form.hidden) { input.focus(); } });
        form.addEventListener("submit", function (ev) {
            ev.preventDefault();
            var email = input.value.trim();
            if (!email) { return; }
            window.stAuth.login("/", "confirm", { username: email });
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
