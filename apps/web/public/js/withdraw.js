/* 계정 탈퇴 (여행자·보호자 화면 공통). api: DELETE /api/me → {deleted: true}
 * 흐름: 안내(지워지는 것) + 이해 체크 → 비밀번호 다시 입력(reauth, prompt=login) → 돌아오면 최종 확인 → 탈퇴
 * - api가 5분 안에 비밀번호를 다시 입력한 토큰만 받으므로(auth_time) 반드시 reauth를 거친다
 * - Cognito 계정 삭제는 api가 사용자 토큰으로 한다(브라우저가 Cognito를 직접 부르지 않음 → CSP 변경 없음)
 * - 순서는 api가 지킨다: 서류 → DB → Cognito. 중간에 실패해도 같은 토큰으로 다시 누르면 이어서 지워진다 */
(function () {
    "use strict";
    var kp = window.kp, api = window.keeperApi, $ = kp.$, el = kp.el;
    var FLAG = "keeper.withdraw";   /* reauth 다녀오는 동안 '탈퇴하려던 중'임을 기억 (탭을 닫으면 사라짐) */
    var MSG = {
        reauth_required: "본인 확인 시간(5분)이 지났어요. 처음부터 다시 해 주세요.",
        scope_missing: "탈퇴에 필요한 로그인 설정이 아직 준비되지 않았어요. 다시 로그인한 뒤 시도해 주세요.",
        documents_remaining: "그 사이 새로 올린 서류가 있어요. 한 번 더 눌러 주세요.",
        cognito_delete_failed: "서류와 기록은 지워졌고 로그인 계정 삭제만 실패했어요. 한 번 더 누르면 이어서 지워져요."
    };
    function flag(v) { try { if (v === undefined) { return sessionStorage.getItem(FLAG); } if (v) { sessionStorage.setItem(FLAG, v); } else { sessionStorage.removeItem(FLAG); } } catch (e) { /* 저장 불가 */ } return null; }

    function card() {
        var main = document.querySelector("main");
        if (!main || $("withdrawCard")) { return null; }
        var c = el("section", "card withdraw");
        c.id = "withdrawCard";
        c.appendChild(el("h2", null, "계정 탈퇴"));
        c.appendChild(el("p", "desc", "탈퇴하면 올린 서류, 보호자 관계, 로그인 계정이 지워지고 되돌릴 수 없어요. 감사 기록은 이름 없이 남아요."));
        var box = el("div", "withdraw-body");
        c.appendChild(box);
        main.appendChild(c);
        return box;
    }
    function start(box) {
        box.textContent = "";
        var agree = el("label", "agree");
        var cb = el("input"); cb.type = "checkbox"; cb.id = "wdAgree";
        agree.appendChild(cb);
        agree.appendChild(el("span", null, " 서류·보호자 관계·로그인 계정이 지워지고 되돌릴 수 없다는 것을 이해했어요."));
        box.appendChild(agree);
        var go = el("button", "btn ghost-red", "비밀번호 확인하고 탈퇴");
        go.type = "button";
        go.addEventListener("click", function () {
            if (!cb.checked) { kp.toast("먼저 안내를 읽고 체크해 주세요."); return; }
            flag("1");
            if (api.isMock()) { confirmStep(box); return; }   /* 체험 모드는 로그인이 없어 바로 최종 확인 */
            window.stAuth.reauth(location.pathname + "?withdraw=1").catch(function () {
                flag(null); kp.toast("본인 확인 화면을 열지 못했어요. 다시 시도해 주세요.");
            });
        });
        box.appendChild(go);
    }
    function confirmStep(box) {
        box.textContent = "";
        box.appendChild(el("p", "withdraw-warn", "본인 확인이 끝났어요. 5분 안에 아래 버튼을 누르면 탈퇴가 완료돼요."));
        var row = el("div", "row-btns");
        var yes = el("button", "btn danger", "탈퇴하기");
        yes.type = "button";
        var no = el("button", "btn", "그만두기");
        no.type = "button";
        no.addEventListener("click", function () { flag(null); start(box); });
        yes.addEventListener("click", function () {
            yes.disabled = true; yes.textContent = "지우는 중…";
            api.call("DELETE", "/api/me").then(function (r) {
                if (r.ok && r.data && r.data.deleted) {
                    flag(null);
                    kp.toast("탈퇴가 끝났어요. 이용해 주셔서 고마워요.");
                    setTimeout(function () { if (api.isMock()) { location.assign("/"); } else { window.stAuth.logout(); } }, 1500);
                    return;
                }
                if (r.status === 401) { flag(null); kp.toast("로그인이 끝났어요. 다시 로그인한 뒤 탈퇴해 주세요."); setTimeout(function () { location.replace("/"); }, 1500); return; }
                var code = r.data && r.data.error;
                kp.toast(MSG[code] || kp.errText(r));
                if (code === "reauth_required" || code === "scope_missing") { flag(null); start(box); return; }
                yes.disabled = false; yes.textContent = "탈퇴하기";
            });
        });
        row.appendChild(yes);
        row.appendChild(no);
        box.appendChild(row);
    }
    function init() {
        var box = card();
        if (!box) { return; }
        var back = new URLSearchParams(location.search).get("withdraw") === "1";
        if (back) { history.replaceState(null, "", location.pathname); }   /* 주소에서 ?withdraw=1 지움 */
        if (back && flag() === "1") { confirmStep(box); $("withdrawCard").scrollIntoView({ block: "center" }); }
        else { flag(null); start(box); }
    }
    window.keeperWithdraw = { init: init };
})();
