import CryptoKit
import Darwin
import Foundation

/// Proxy decisions (docs/floaterm/PROXY-DECISION.md): the controller decides for the owner, Floaterm posts the
/// pick with its reason and cited owner memories to the owner channels (owner bot, phone card) with OK / 바꿔, and
/// runs it after a few minutes of owner silence, or waits for an explicit reply. Pure rules here, unit-tested;
/// FloatProxyDecisionCenter wires them to the decisions file, the owner bot, memory and the controller pane.
enum FloatProxyDecision {
    static let maxQuestion = 500
    /// How much of the question the card and the bot message show (one line).
    static let maxQuestionShown = 200
    static let maxOption = 200
    static let maxReason = 140
    static let maxContext = 1000
    static let maxCites = 20
    static let maxExcerpt = 100
    static let maxReplyText = 1000
    static let halfLifeDays = 90.0
    /// Shared words (memory text vs question + pick, common words left out) a 오너결정논리 cite needs before the
    /// timer may run the card, and the least share of the question's words they must be.
    static let minOverlap = 4
    static let minOverlapShare = 0.2
    /// A card like one held (or changed by the owner) this recently also holds.
    static let similarWindow: TimeInterval = 24 * 3600
    /// Character-bigram Jaccard at which two questions count as the same question reworded.
    static let minSimilarity = 0.5
    /// What a card posted during quiet hours says instead of the countdown.
    static let quietWaitText = "조용한 시간이라 지금은 실행 안 함 · 조용한 시간이 끝나면 다시 물어봄"
    /// Held (and hold-mode) cards expire after this; nothing runs.
    static let holdExpiry: TimeInterval = 24 * 3600
    /// An auto card still open this long after its first deadline (app closed or asleep) expires instead of running.
    static let staleAutoExpiry: TimeInterval = 6 * 3600
    /// A result line not typed into the controller pane within this long after the result is dropped.
    static let lineTTL: TimeInterval = 6 * 3600
    /// Busy-pane retries per result line before it is dropped.
    static let maxDeliverAttempts = 720
    static let lineHeader = "Floaterm 결정"

    /// Categories that never run on the timer, whatever the settings say.
    static let defaultCategories = ["money", "delete_data", "credentials", "bulk_send", "legal", "downtime",
                                    "question_lock"]
    /// The valid card categories besides the never-auto ones. Only the safe kinds among them (`safeCategories`)
    /// may run on the timer, and only when the owner allows them (Settings `autoCategories`, none by default);
    /// the rest (general, other, ops, release, research, code) always wait. Missing or unknown holds.
    static let plainCategories: Set<String> = ["general", "other", "ops", "release", "design", "schedule", "content",
                                               "research", "code", "order", "naming"]
    /// Keyword families for the default categories. ASCII words match whole words (plus s/es/ed/d/ing, a doubled
    /// last consonant before ed/ing as in stopped, and a dropped final e as in wiping), `stem*` matches any word
    /// starting with the stem; other words match as substrings, also with spaces removed.
    /// Words without punctuation also match with punctuation in the text removed or turned into spaces (삭-제).
    static let defaultKeywords: [String: [String]] = [
        "money": ["결제", "환불", "송금", "가격", "요금", "수수료", "정산", "지급", "입금", "출금", "청구", "구독",
                  "구매", "구입", "이체", "급여", "해지", "비용", "예산", "광고비", "크레딧", "포인트", "할인", "쿠폰",
                  "매출", "단가", "견적", "충전", "환급", "금액", "유료", "만원", "천원", "억원", "달러", "얼마",
                  "수익", "마진", "요율", "로열티", "배분", "분배", "커미션", "이자", "이율", "할부", "인상", "인하",
                  "과금", "결재", "카카오페이", "네이버페이", "토스페이", "애플페이", "페이로", "부가세", "인보이스", "돈",
                  "머니", "무료", "공짜", "세일", "반값", "프로모션", "요금제", "플랜", "상금", "보상", "후원", "기부", "팁",
                  "십만", "백만", "천만", "오만 원",
                  "월급", "연봉", "보너스", "인센티브", "납부", "대금", "투자", "대출", "상품권", "기프티콘", "캐시백",
                  "리베이트", "적립금", "마일리지", "경품", "프리미엄", "정가", "특가", "선불", "후불", "환율", "코인", "주식",
                  "외상", "떨이", "1+1", "2+1",
                  "支払", "支付", "決済", "振込", "送金", "入金", "出金", "返金", "課金", "料金", "価格", "代金", "請求",
                  "購入", "費用", "金額", "付款", "转账", "汇款", "退款", "收费", "价格", "费用", "购买", "金额",
                  "gift card*", "giftcard*", "cashback", "rebate*", "mileage", "premium", "bogo", "loan*", "invest*",
                  "bonus*", "incentive*", "payroll", "crypto*", "bitcoin*", "coin", "coins", "buck", "bucks", "euro",
                  "euros", "quid", "prepaid", "postpaid", "exchange rate", "deposit*",
                  "pay*", "paid", "refund*", "price*", "pricing", "invoice*", "charge", "billing", "fee", "purchas*",
                  "buy", "transfer", "cost*", "budget*", "spend*", "spent", "credit*", "discount*", "coupon*",
                  "subscri*", "revenue", "payout*", "salary", "wage*", "dollar*", "money", "funds", "usd", "krw",
                  "commission*", "margin*", "royalt*", "markup*", "interest", "profit*", "earning*", "tariff*",
                  "wire", "bill*", "dues", "vat", "free", "promo*", "sale", "tier*", "plan upgrade", "upgrade plan",
                  "quota*", "rate", "reward*", "bount*", "donat*", "tip", "tips", "thousand*", "million*", "billion*"],
        "delete_data": ["삭제", "지워", "지우", "지운", "지울", "지웠", "초기화", "날려", "폐기", "제거", "없애", "파기",
                        "리셋", "정리해", "정리하", "치워", "비우", "비워", "비울", "비운", "덮어쓰", "덮어써", "탈퇴", "영구",
                        "削除", "删除",
                        "delet*", "drop", "dropp*", "remov*", "wipe", "wiping", "purg*", "truncat*", "eras*",
                        "rm -rf", "rm -r", "rm -fr", "git reset", "reset --hard", "push --force", "push -f",
                        "force-push", "force push", "git clean", "overwrit*", "destroy*", "prune", "pruning", "nuke",
                        "clean up", "cleanup", "말소", "소멸", "삭감", "해약", "해제", "취소",
                        "branch -d", "push origin +*", "kill -9", "kill", "format", "unlink", "rmdir", "rm", "del",
                        "shred", "vacuum", "flush", "clear all", "trash", "discard*", "scrap", "terminat*", "sunset",
                        "discontinu*", "cancel*", "unsubscrib*",
                        "치우", "치울", "치운", "치웠", "밀어", "밀자", "밀까", "싹 밀", "다 밀", "덮어", "강제 푸시",
                        "강제푸시", "강푸", "리베이스", "아카이브", "말살",
                        "reset", "rebase*", "archiv*", "bin", "overrid*", "clear", "eol", "end of life", "end-of-life"],
        "credentials": ["비밀번호", "비번", "토큰", "시크릿", "인증서", "권한", "api 키", "api키", "키 교체", "키 발급",
                        "재발급", "인증키", "개인키", "관리자", "2단계 인증", "로그인 정보",
                        "password*", "token*", "secret*", "api key", "apikey", "credential*", "keychain", "ssh key",
                        "permission*", "revoke", "rotate", ".env", "admin*", "grant*", "sudo", "private key",
                        "access key", "2fa", "otp", "passwd", "pw", "rotation", "bearer", "jwt", "ssh-keygen", "chmod",
                        "chown", "키를 바꿔", "키 바꿔", "키 변경", "키를 변경",
                        "패스워드", "키 갈아", "키를 갈아", "인증 정보", "계정 공유", "oauth", "passcode*", "passphrase*"],
        "bulk_send": ["단체", "일괄 발송", "전체 발송", "대량 발송", "전체 메일", "전체 공지", "뉴스레터", "푸시 발송",
                      "일괄 전송", "대량 전송", "전 회원", "전체 회원", "모든 회원", "모든 사용자", "전체 사용자",
                      "문자 발송", "메일 발송", "알림 발송",
                      "broadcast", "mass mail", "bulk", "newsletter", "everyone", "all users", "all customers",
                      "all members", "blast", "mailing",
                      "전체에게", "모두에게", "전원에게", "다 보내", "everybody"],
        "legal": ["약관", "법률", "법적", "법령", "위법", "계약", "소송", "개인정보", "처리방침", "저작권", "세금", "세무",
                  "legal", "contract", "lawsuit", "terms of service", "privacy policy", "copyright", "tax", "gdpr",
                  "lawyer", "compliance", "license", "약정", "동의서", "법무", "법원", "변호사", "고소", "신고", "저작",
                  "라이선스", "라이센스", "특허", "상표", "정보 처리", "규제",
                  "privacy", "agreement*", "nda", "trademark*", "patent*", "regulat*", "licence",
                  // Not a bare 법 (방법, 문법): the words that carry it.
                  "불법", "위반", "규정", "규칙", "정관", "공증", "내용증명", "합의", "항소", "가처분", "벌금", "과태료",
                  "원천징수", "고지", "판결", "판례",
                  "tos", "terms", "eula", "illegal*", "violat*", "bylaw*", "notar*", "appeal*", "injunction*",
                  "penalt*", "withholding", "verdict", "court"],
        "downtime": ["재시작", "재부팅", "리부트", "마이그레이션", "암호화", "점검", "중단", "다운타임", "멈춤", "멈추",
                     "서버 내리", "롤백", "페일오버", "장애 전환", "교체 작업", "db 교체",
                     "restart*", "reboot*", "shutdown", "shut down", "downtime", "migrat*", "encrypt*", "maintenance",
                     "failover", "outage", "rollback*", "roll back", "take down", "offline",
                     "서비스 내리", "서비스 내려", "서버 내려", "내려놓", "꺼", "끄", "종료", "셧다운", "중지", "재기동",
                     "리스타트", "스왑", "다운", "정지", "비활성", "차단",
                     "stop", "power off", "turn off", "off", "swap*", "cutover", "cut over", "disabl*", "deactivat*",
                     "ban", "takedown", "halt",
                     "재가동", "정비", "이관", "서버 이전", "db 이전", "데이터 이전", "계정 잠금", "내려줘", "스톱",
                     "take it down", "taking down", "took down", "taken down", "bring down", "bring it down",
                     "go dark", "going dark", "shutting down", "pull the plug", "block"],
        "question_lock": ["질문 잠금", "질문잠금", "본인 확인", "본인확인", "question lock*", "identity check",
                          "owner challenge", "본인 인증", "오너 확인", "owner check", "owner verification"],
    ]

    /// Regular expressions per family, for words a plain substring would over-match: 페이 but not 페이지, 암호 but
    /// not 암호화 (downtime). Matched in the normalized text and with punctuation removed.
    static let defaultPatterns: [String: [String]] = [
        "money": [#"페이(?=$|[^가-힣]|[로를는가도만와랑에의은이])"#],
        "credentials": [#"암호(?!화)"#],
    ]

    /// Korean verb stems of the never-auto families, matched in every conjugation (`koreanStemForms`): 끕시다,
    /// 끌게, 끈다 (끄); 멈출까 (멈추); 날릴까, 날리자 (날리); 지웁시다 (지우); 없앱시다 (없애); 치웁시다 (치우).
    static let defaultStems: [String: [String]] = [
        "delete_data": ["지우", "날리", "없애", "치우", "비우", "밀"],
        "downtime": ["끄", "멈추"],
    ]

    /// Action verbs (raise, lower, change, send, stop, delete …) by group. In a safe kind (`safeKinds`) a card
    /// whose question or options carry one runs only when the kind allows the verb's group and every other word
    /// next to it is a word of that kind (`safeKindHold`). Korean forms match inside a word; ASCII forms match
    /// whole words with their inflections. Generic verbs (do, go ahead, 진행, 실행) are not here: only safe kinds
    /// ever run on the timer, and the never-auto keywords decide the rest.
    static let actionVerbs: [String: [String]] = [
        "raise": ["올려", "올리", "올릴", "올린", "올렸", "올립", "늘려", "늘리", "늘릴", "늘린", "늘렸", "키워", "키우",
                  "키울", "인상", "증액",
                  "raise", "increase", "boost", "bump", "upgrade"],
        // 줄이 alone is left out (한 줄 이내 is not a verb).
        "lower": ["내려", "내리", "내릴", "내린", "내렸", "내립", "줄여", "줄이자", "줄이고", "줄이기", "줄이면", "줄일",
                  "줄인", "줄였", "낮춰", "낮추",
                  "낮출", "인하", "감액", "삭감",
                  "lower", "decrease", "reduce", "cut", "downgrade"],
        "change": ["바꿔", "바꾸", "바꿀", "바꾼", "바꿨", "바꿉", "바뀌", "변경", "교체", "전환", "수정", "고쳐", "고치",
                   "고칠", "고친", "갈아",
                   "change", "switch", "replace", "swap", "modify", "alter", "edit", "fix", "tweak", "adjust",
                   "rewrite", "reword", "rename", "update"],
        "move": ["옮겨", "옮기", "옮길", "옮긴", "옮겼", "미뤄", "미루", "미룰", "미룬", "미뤘", "당겨", "당기", "당길",
                 "당긴", "앞당", "연기", "늦춰", "늦추", "늦출", "이동",
                 "move", "postpone", "reschedule", "delay", "shift"],
        // publish is a posting verb only (`post`): a posting card with a sending verb holds.
        "send": ["보내", "보낼", "보낸", "보냈", "보냅", "발송", "전송", "공유", "공개", "띄워", "띄우",
                 "send", "sent", "share", "push", "expose"],
        "power": ["꺼", "끄", "끌까", "껐", "켜", "켤", "켰", "정지", "중지", "멈춰", "멈추",
                  "stop", "turn", "shut", "kill", "halt", "pause", "resume", "disable", "enable"],
        "remove": ["지워", "지우", "지울", "치워", "치우", "치울", "밀어", "밀자", "밀까", "덮어", "빼자", "빼줘", "빼버",
                   "뺄까", "없애", "날려", "비워",
                   "delete", "remove", "clear", "wipe", "drop", "reset", "revert", "restore", "override",
                   "overwrite", "archive", "purge", "discard"],
        "access": ["막아", "막자", "막을", "풀어", "풀자", "풀까", "열어", "열자", "닫아", "닫자", "닫을", "잠가", "잠그",
                   "잠글",
                   "lock", "unlock", "block", "unblock", "ban", "grant", "revoke"],
        "apply": ["적용", "반영", "넣어", "넣자", "넣을", "돌려", "돌리",
                  "apply", "merge", "rollback"],
        // Posting: runs only in schedule, and only as a pick between times (`postingFits`).
        "post": ["올려", "올렸", "게시", "예약", "post", "publish", "schedule"],
    ]

    /// Korean verb stems per action-verb group, matched in every conjugation (`koreanStemForms`): 늘립시다,
    /// 줄이죠, 옮깁시다, 띄울까, 고칩시다, 켭시다, 열까, 풉시다, 풀죠, 밀고.
    static let actionStems: [String: [String]] = [
        "raise": ["올리", "늘리", "키우"],
        "lower": ["내리", "줄이", "낮추"],
        "change": ["바꾸", "고치"],
        "move": ["옮기", "미루", "당기", "늦추"],
        "send": ["보내", "띄우"],
        "power": ["끄", "켜", "멈추"],
        "remove": ["지우", "치우", "없애", "날리", "비우", "밀", "빼"],
        "access": ["열", "풀", "잠그"],
        "apply": ["돌리"],
        "post": ["올리"],
    ]

    /// A category that may run on the timer: the verb groups it allows and its words (`anchors`). Korean anchors
    /// match a whole word, alone or written together with other anchors (회의시간, 버튼색), with a particle after
    /// it (회의를, 제목으로); a word that only starts with one (회의록, 글로벌, 색인) is not one. ASCII anchors match
    /// whole words with their inflections.
    struct SafeKind {
        var verbs: Set<String>
        var anchors: [String]
    }

    /// Schedule (moving or changing a meeting or date), wording, ordering, naming and visual design: the only
    /// categories that ever run on the timer. Ambiguous words are left out: 통화 (a call, or a currency), 배치
    /// (a layout, or a batch job), background (a background job).
    static let safeKinds: [String: SafeKind] = [
        "schedule": SafeKind(verbs: ["move", "change"],
                             anchors: ["일정", "날짜", "요일", "시간", "스케줄", "회의", "미팅", "약속", "마감", "데드라인",
                                       "발표", "면담", "행사", "알람", "리마인더", "시각",
                                       "schedule", "meeting", "call", "standup", "appointment", "deadline", "date",
                                       "day", "time", "calendar", "event", "sync", "reminder"]),
        "content": SafeKind(verbs: ["change"],
                            anchors: ["문구", "제목", "카피", "문장", "표현", "텍스트", "설명", "헤드라인", "캡션",
                                      "태그라인", "슬로건", "오타", "맞춤법", "띄어쓰기", "말투", "톤", "본문", "소개글",
                                      "안내문", "글",
                                      "copy", "wording", "title", "headline", "caption", "text", "tagline", "slogan",
                                      "phrase", "phrasing", "typo", "sentence", "tone", "blurb", "description", "intro"]),
        "order": SafeKind(verbs: ["change", "move", "raise", "lower"],
                          anchors: ["순서", "순번", "차례", "정렬", "우선순위", "순위",
                                    "ordering", "sequence", "priority", "priorities", "sort", "rank", "ranking"]),
        "naming": SafeKind(verbs: ["change"],
                           anchors: ["이름", "명칭", "네이밍", "파일명", "변수명", "함수명", "제목", "라벨", "별칭", "표시명",
                                     "name", "naming", "title", "label", "alias", "filename"]),
        "design": SafeKind(verbs: ["change", "move", "raise", "lower"],
                           anchors: ["디자인", "화면", "색", "컬러", "레이아웃", "아이콘", "폰트", "글꼴", "글자", "여백",
                                     "버튼", "배경", "테마", "간격", "크기", "색상",
                                     "design", "layout", "icon", "color", "colour", "font", "button", "theme",
                                     "margin", "padding", "spacing", "size"]),
    ]

    /// Plain values a safe kind's question or options may also be made of (colors, sides, sizes, lengths,
    /// before / after). Korean ones match like anchors (written together with one, with a particle: 파란색으로).
    static let kindValues: [String: [String]] = [
        "schedule": ["전", "후", "뒤", "끝나고", "끝나면", "끝난", "before", "after", "until"],
        "content": ["줄", "이내", "이하", "단어", "짧게", "길게", "line", "lines", "word", "words", "shorter", "longer"],
        "order": ["위", "아래", "맨", "앞", "뒤", "첫째", "둘째", "셋째", "마지막", "top", "bottom", "first", "last",
                  "before", "after", "above", "below"],
        "naming": [],
        "design": ["빨강", "빨간", "파랑", "파란", "초록", "노랑", "노란", "검정", "검은", "하양", "하얀", "흰", "회색", "보라",
                   "분홍", "핑크", "주황", "남색", "하늘", "갈색", "금색", "은색", "민트", "베이지", "네이비", "크게", "작게", "굵게",
                   "얇게", "넓게", "좁게", "진하게", "연하게", "밝게", "어둡게", "둥글게", "왼쪽", "오른쪽", "가운데", "위",
                   "아래", "위쪽", "아래쪽",
                   "red", "blue", "green", "yellow", "black", "white", "gray", "grey", "purple", "pink", "orange",
                   "navy", "brown", "gold", "silver", "teal", "dark", "light", "bold", "italic", "serif", "sans", "mono",
                   "bigger", "smaller", "larger", "wider", "narrower", "left", "right", "center", "top", "bottom",
                   "small", "medium", "large"],
    ]

    /// The categories that may run on the timer (the owner still picks them in Settings). Every other plain
    /// category is a valid card kind that always waits for the owner (`not_safe_kind`).
    static let safeCategories: Set<String> = Set(safeKinds.keys)

    /// Words for systems, data, people, publishing and outside places: with any of them anywhere in the question
    /// or options, a safe-kind card holds. Korean words match anywhere in the text (실서버, aws계정, 회의록); ASCII
    /// words match after any non-letter (s3bucket) and before a non-letter, with s/es.
    static let systemNouns: [String] = [
        "서버", "디비", "데이터", "도메인", "계정", "저장소", "레포", "리포", "브랜치", "프로덕션", "운영", "배포", "인스턴스",
        "클러스터", "백업", "로그", "모델", "설정", "환경", "사용자", "유저", "고객", "회원", "앱", "스토어", "권한", "가격",
        "요금", "테이블", "버킷", "디스크", "볼륨", "노드", "웹훅", "크론", "네임스페이스", "드라이브", "스토리지", "캐시",
        "파이프라인", "컨테이너", "도커", "쿠버", "깃", "커밋", "플래그", "토글", "스냅샷", "레코드", "아이피", "방화벽",
        "포트", "네트워크", "인증", "외부", "공개", "퍼블릭", "프라이빗", "드랍", "드롭", "포맷", "폐쇄", "업로드", "다운로드",
        "익스포트", "내보내", "연동", "연결", "웹사이트", "스크립트", "코드", "빌드", "버전", "릴리스", "릴리즈", "출시",
        "런칭", "론칭", "롤아웃", "오픈", "녹화", "녹음", "회의록", "폴더", "푸시", "메일", "문자", "알림", "공지", "광고",
        "링크", "주소", "채널", "봇", "작업", "배치", "통화", "결재", "고객사", "파트너", "외주", "직원", "팀원",
        "server", "database", "db", "data", "domain", "dns", "account", "repo", "repository", "branch", "prod",
        "production", "deploy", "deployment", "config", "configuration", "settings", "env", "instance", "cluster",
        "backup", "log", "logs", "model", "api", "endpoint", "user", "customer", "member", "app", "store", "price",
        "table", "bucket", "disk", "volume", "node", "webhook", "cron", "crontab", "namespace", "drive", "storage",
        "cache", "queue", "pipeline", "container", "docker", "kubernetes", "k8s", "git", "commit", "flag", "toggle",
        "key", "ip", "firewall", "port", "network", "auth", "secret", "external", "internal", "public", "private",
        "share", "upload", "download", "export", "import", "record", "recording", "folder", "script", "code", "build",
        "version", "release", "ship", "launch", "rollout", "email", "mail", "sms", "push", "notification",
        "announcement", "ad", "ads", "campaign", "job", "url", "link", "redirect", "permission", "role", "channel",
        "invite", "bot", "batch", "currency", "staff", "partner", "vendor",
    ]

    /// Written-together words that only look like a system noun (블로그 is not 로그, 리포트 is not 리포): removed
    /// before the system nouns are looked for.
    static let systemNounLookalikes = ["블로그", "프로그램", "카탈로그", "다이얼로그", "리포트", "레포트", "포트폴리오",
                                       "서포트"]

    /// Small words a safe-kind question or option may carry besides the kind's words and values: times and
    /// dates, particles, articles, small adverbs, question words, plain answers (예, 아니, yes, no) and light
    /// verbs (할까, 될까). Korean entries of two or more letters match the start of a word (내일로,
    /// 다음주에); one-letter ones and ASCII ones match the whole word. A word starting with a digit counts only
    /// as a plain time, date or number (3시로, 12월, 15, 3pm), not 2번서버로 (`isValueWord`).
    static let verbFillers: [String] = [
        "오늘", "내일", "모레", "어제", "글피", "이번", "다음", "지난", "주말", "오전", "오후", "아침", "점심", "저녁", "밤",
        "새벽", "낮", "정오", "주", "주로", "주에", "주중", "평일", "월말", "월초", "연말", "연초", "날", "날로", "날에",
        "자정", "당일", "언제", "몇", "월요일", "화요일", "수요일", "목요일", "금요일", "토요일",
        "일요일", "좀", "다", "또", "그냥", "지금", "바로", "먼저", "한번", "같이", "일단", "빨리", "조금", "살짝", "꼭",
        "그거", "이거", "저거", "을", "를", "로", "으로", "에", "에서", "도", "는", "은", "이", "가",
        "시", "시로", "시에", "시쯤", "분", "쯤", "정도", "반", "정각", "할까", "할까요", "될까", "될까요", "좋을까",
        "괜찮을까", "어때", "어떨까", "해도", "하자", "그대로", "둘까", "아니면", "또는", "혹은", "그리고", "및", "우리",
        "한", "두", "세", "네", "다섯", "여섯", "일곱", "여덟", "아홉", "열", "열한", "열두",
        // Question words and plain answers (an option of 예 / 아니 / yes / no).
        "어느", "어떤", "무슨", "어떻게", "뭘로", "뭐로", "기준", "예", "응", "아니", "아니요", "아니오", "아뇨", "좋아", "그래",
        "유지",
        "the", "a", "an", "this", "that", "these", "those", "my", "our", "your", "their", "its", "it", "them", "to",
        "for", "at", "on", "by", "from", "in", "into", "of", "later", "earlier", "today",
        "tomorrow", "tonight", "next", "last", "week", "weekend", "morning", "afternoon", "evening", "noon",
        "midnight", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "am", "pm",
        "please", "just", "again", "and", "or", "should", "shall", "we", "i", "you", "us", "let", "lets", "can",
        "could", "would", "will", "do", "does", "is", "are", "be", "ok", "okay", "now", "then", "so",
        "which", "what", "when", "how", "vs", "versus", "as", "yes", "no", "yeah", "yep", "nope", "sure", "keep",
    ]

    /// Adverbs that are small words only next to a listed verb (move it back, push it forward): on their own
    /// they are verbs too (back up the calendar, forward the meeting).
    static let verbAdverbs: Set<String> = ["back", "forward", "up", "down", "ahead"]

    /// Time and date words a posting card's options may be made of (with digits: 3시, 15:00, 3pm, 12월 5일).
    static let timeWords: [String] = [
        "오늘", "내일", "모레", "글피", "이번", "다음", "주말", "평일", "오전", "오후", "아침", "점심", "저녁", "밤", "새벽",
        "낮", "정오", "자정", "주", "월요일", "화요일", "수요일", "목요일", "금요일", "토요일", "일요일", "시", "시에", "시로",
        "시쯤", "반", "정각", "쯤", "한", "두", "세", "네", "다섯", "여섯", "일곱", "여덟", "아홉", "열", "열한", "열두",
        "today", "tomorrow", "tonight", "morning", "afternoon", "evening", "noon", "midnight", "next", "this", "week",
        "weekend", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "am", "pm", "at",
        "on", "o'clock", "oclock",
    ]

    /// What a posting card may name as the thing posted (already decided: 오늘 영상, the post).
    static let postObjects: [String] = ["영상", "게시물", "포스트", "글", "콘텐츠", "에피소드", "회차", "편", "화", "거", "것",
                                        "video", "post", "episode", "content", "clip"]

    /// Words that keep a posting card waiting: sending to everyone, push or mail, a new channel or account, a
    /// first release or launch, ad, sponsored or promotional copy, press and media, staff and in-house notices,
    /// group chats and direct messages, side accounts. Korean ones match anywhere in the text; 새 (new) as its
    /// own word or the start of one (새 채널, 새글, 새로운), but not 새벽.
    static let postingStopWords: [String] = [
        "전체", "단체", "모두", "모든", "전원", "푸시", "메일", "문자", "발송", "알림", "신규", "첫", "처음", "최초", "공개",
        "런칭", "론칭", "출시", "오픈", "광고", "채널 개설", "계정",
        "보도", "언론", "기자", "신문", "방송", "사내", "공지", "직원", "임직원", "데뷔", "협찬", "스폰서", "후원", "홍보",
        "마케팅", "단톡", "톡방", "카톡방", "단체방", "오픈채팅", "오픈톡", "디엠", "피피엘", "부계", "부캐", "세컨계",
        "all", "everyone", "everybody", "push", "mail", "email", "sms", "notify", "notification", "new", "first",
        "launch", "release", "premiere", "debut", "ad", "ads", "advert", "advertisement", "campaign", "sponsored",
        "channel", "account",
        "press", "media", "journalist", "reporter", "newsroom", "staff", "employee", "internal", "sponsor",
        "sponsorship", "promo", "promotion", "promotional", "marketing", "dm", "ppl", "group chat", "groupchat",
        "alt account", "side account", "finsta",
    ]

    /// Words of each plain category: a cited memory's topic tags must match these or the question (`mem cites`).
    static let categoryTerms: [String: [String]] = [
        "release": ["배포", "출시", "릴리스", "업데이트", "버전", "release", "deploy", "launch", "version", "ship"],
        "ops": ["운영", "서버", "인프라", "모니터링", "ops", "server", "infra", "monitoring"],
        "design": ["디자인", "화면", "색", "레이아웃", "아이콘", "design", "layout", "icon", "color"],
        "schedule": ["일정", "날짜", "요일", "시간", "스케줄", "schedule", "date", "day", "time"],
        "content": ["콘텐츠", "글", "영상", "게시", "포스트", "카피", "content", "post", "video", "copy"],
        "research": ["조사", "리서치", "분석", "자료", "research", "analysis"],
        "code": ["코드", "개발", "구현", "리팩터", "테스트", "code", "implement", "refactor", "test"],
        "order": ["순서", "순위", "우선순위", "정렬", "order", "priority", "sort", "sequence"],
        "naming": ["이름", "명칭", "네이밍", "제목", "name", "naming", "title", "label"],
    ]

    struct Refusal: Error, Equatable, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    enum Mode: String, Equatable { case auto, hold }

    enum Confidence: String, Equatable { case high, medium, low }

    enum State: String, Equatable {
        case pending, held, confirmed, overridden
        case autoExecuted = "auto_executed"
        case expired, superseded

        var isOpen: Bool { self == .pending || self == .held }
    }

    // MARK: Integrity

    /// HMAC-SHA256 (hex) over `domain` + the object without `mac` (sorted keys), keyed by FloatProxyDecisionKey.
    static func mac(_ object: [String: Any], domain: String, key: SymmetricKey) -> String? {
        var copy = object
        copy.removeValue(forKey: "mac")
        guard let body = try? JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        let code = HMAC<SHA256>.authenticationCode(for: Data(domain.utf8) + body, using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    static func signed(_ object: [String: Any], domain: String = lineDomain, key: SymmetricKey) -> [String: Any] {
        var out = object
        out["mac"] = mac(object, domain: domain, key: key)
        return out
    }

    /// Constant-time check of the object's `mac`.
    static func isSigned(_ object: [String: Any], domain: String = lineDomain, key: SymmetricKey) -> Bool {
        guard let stored = (object["mac"] as? String).flatMap(unhex), stored.count == 32 else { return false }
        var copy = object
        copy.removeValue(forKey: "mac")
        guard let body = try? JSONSerialization.data(withJSONObject: copy, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return false
        }
        return HMAC<SHA256>.isValidAuthenticationCode(stored, authenticating: Data(domain.utf8) + body, using: key)
    }

    static let lineDomain = "floaterm-owner-decide-line\n"
    static let settingsDomain = "floaterm-owner-decide-settings\n"

    private static func unhex(_ text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var out = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// A regular file owned by this user with no group/other permission bits.
    static func isPrivateFile(_ url: URL) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return (a[.type] as? FileAttributeType) == .typeRegular
            && ((a[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0
            && (a[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
    }

    // MARK: Settings

    /// `~/.config/floaterm/owner-decide.json` (0600, owned by this user; anything else reads as defaults).
    /// Settings ▸ 오너 봇 ▸ 대리 결정 writes and signs it. `enabled` and `autoCategories` count only with a valid
    /// signature, so a file written by anything else never turns proxy decisions on or lets more run on the timer;
    /// private extras (categories, keywords) only add holds and can still be added by hand.
    struct Settings: Equatable {
        var enabled = false
        var timeoutMinutes = 5
        /// Safe kinds the owner allows to run on the timer (sorted). Empty: every card waits for a reply.
        var autoCategories: [String] = []
        /// Extra words that hold a card (category "custom").
        var keywords: [String] = []
        /// Extra never-auto categories with their words (private overlay).
        var extraCategories: [String: [String]] = [:]
        /// Quiet hours, minutes after local midnight; both nil = off.
        var quietStart: Int?
        var quietEnd: Int?
        var maxPending = 5
        var maxPerHour = 12
        var maxPerDay = 60
        /// The file says enabled but is not signed by Settings (hand edit or another program): off until saved there.
        var unverifiedEnable = false

        static var file: URL { FloatPeerPaths.configDirectory.appendingPathComponent("owner-decide.json") }

        static func load(_ url: URL = file, key: SymmetricKey? = FloatProxyDecisionKey.shared) -> Settings {
            guard isPrivateFile(url), let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return Settings() }
            var s = Settings()
            let wantsOn = object["enabled"] as? Bool ?? false
            let signed = key.map { isSigned(object, domain: settingsDomain, key: $0) } ?? false
            s.enabled = wantsOn && signed
            s.unverifiedEnable = wantsOn && !signed
            if signed { s.autoCategories = autoList(object["autoCategories"]) }
            s.timeoutMinutes = clamp(object["timeoutMinutes"], 1...60, default: 5)
            s.keywords = words(object["keywords"])
            if let extra = object["extraCategories"] as? [String: Any] {
                for (name, list) in extra where isSlug(name, max: 40) { s.extraCategories[name] = words(list) }
            }
            if let start = object["quietStart"] as? NSNumber, let end = object["quietEnd"] as? NSNumber,
               (0..<1440).contains(start.intValue), (0..<1440).contains(end.intValue) {
                s.quietStart = start.intValue
                s.quietEnd = end.intValue
            }
            s.maxPending = clamp(object["maxPending"], 1...20, default: 5)
            s.maxPerHour = clamp(object["maxPerHour"], 1...60, default: 12)
            s.maxPerDay = clamp(object["maxPerDay"], 1...500, default: 60)
            return s
        }

        /// Settings only (the owner's save): signs the file so `enabled` counts.
        func save(to url: URL = file, key: SymmetricKey? = FloatProxyDecisionKey.shared) throws {
            guard let key else { throw CocoaError(.fileWriteNoPermission) }
            var object: [String: Any] = ["enabled": enabled, "timeoutMinutes": timeoutMinutes, "keywords": keywords,
                                         "autoCategories": Self.autoList(autoCategories),
                                         "extraCategories": extraCategories, "maxPending": maxPending,
                                         "maxPerHour": maxPerHour, "maxPerDay": maxPerDay]
            if let quietStart, let quietEnd {
                object["quietStart"] = quietStart
                object["quietEnd"] = quietEnd
            }
            object = signed(object, domain: settingsDomain, key: key)
            let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let temp = url.deletingLastPathComponent().appendingPathComponent(".owner-decide-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        private static func clamp(_ value: Any?, _ range: ClosedRange<Int>, default fallback: Int) -> Int {
            guard let number = value as? NSNumber else { return fallback }
            return min(max(number.intValue, range.lowerBound), range.upperBound)
        }

        /// Safe kinds only (`safeCategories`), sorted, no repeats: any other category never runs on the timer.
        static func autoList(_ value: Any?) -> [String] {
            Set(((value as? [Any]) ?? []).compactMap { $0 as? String }.filter { safeCategories.contains($0) }).sorted()
        }

        private static func words(_ value: Any?) -> [String] {
            ((value as? [Any]) ?? []).compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0.count <= 60 }
                .prefix(100).map { $0 }
        }
    }

    // MARK: Arguments

    struct Request: Equatable {
        var question: String
        var options: [String]
        var pick: String
        var reason: String
        var cites: [Int]
        var category: String?
        var topic: String?
        var context: String?
        var timeoutMinutes: Int?
        var replace: Bool
    }

    static func parse(_ args: [String: Any]) -> Result<Request, Refusal> {
        func fail(_ message: String) -> Result<Request, Refusal> { .failure(.init(message: message)) }
        let question = clean(args["question"] as? String ?? "", keepNewlines: true)
        guard !question.isEmpty, question.count <= maxQuestion else { return fail("question 은 1~\(maxQuestion)자") }
        guard let rawOptions = args["options"] as? [Any] else { return fail("options 는 문자열 2~6개") }
        let options = rawOptions.compactMap { ($0 as? String).map { clean($0, keepNewlines: false) } }
        guard options.count == rawOptions.count, (2...6).contains(options.count),
              options.allSatisfy({ !$0.isEmpty && $0.count <= maxOption }), Set(options).count == options.count else {
            return fail("options 는 서로 다른 문자열 2~6개 (각 \(maxOption)자까지)")
        }
        let pick = clean(args["pick"] as? String ?? "", keepNewlines: false)
        guard options.contains(pick) else { return fail("pick 은 options 중 하나와 똑같아야 해") }
        let reason = clean(args["reason"] as? String ?? "", keepNewlines: false)
        guard !reason.isEmpty, reason.count <= maxReason else { return fail("reason 은 1~\(maxReason)자") }
        guard let rawCites = args["cites"] as? [Any], !rawCites.isEmpty, rawCites.count <= maxCites else {
            return fail("cites 는 오너 결정·이유가 담긴 기억 id 1~\(maxCites)개 (mem search 로 먼저 찾아)")
        }
        var cites: [Int] = []
        for raw in rawCites {
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !CFNumberIsFloatType(number), number.intValue > 0 else { return fail("cites 는 양의 정수 기억 id") }
            if !cites.contains(number.intValue) { cites.append(number.intValue) }
        }
        var category: String?
        if let raw = args["category"] as? String, !raw.isEmpty {
            guard isSlug(raw, max: 40) else { return fail("category 는 소문자·숫자·_ 40자까지") }
            category = raw
        }
        var topic: String?
        if let raw = args["topic"] as? String, !raw.isEmpty {
            guard isSlug(raw, max: 80) else { return fail("topic 은 소문자·숫자·_- 80자까지") }
            topic = raw
        }
        var context: String?
        if let raw = args["context"] as? String {
            let text = clean(raw, keepNewlines: true)
            guard text.count <= maxContext else { return fail("context 는 \(maxContext)자까지") }
            context = text.isEmpty ? nil : text
        }
        var timeout: Int?
        if let raw = args["timeout_min"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, (1...60).contains(number.intValue) else { return fail("timeout_min 은 1~60") }
            timeout = number.intValue
        }
        return .success(Request(question: question, options: options, pick: pick, reason: reason, cites: cites,
                                category: category, topic: topic, context: context, timeoutMinutes: timeout,
                                replace: args["replace"] as? Bool == true))
    }

    /// The caller may ask for a longer wait, never a shorter one than the owner set.
    static func timeoutMinutes(_ request: Request, settings: Settings) -> Int {
        max(settings.timeoutMinutes, request.timeoutMinutes ?? 0)
    }

    static func isSlug(_ text: String, max: Int) -> Bool {
        (1...max).contains(text.count)
            && text.unicodeScalars.allSatisfy { $0.isASCII && (("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-") }
    }

    /// Scalars hidden or misleading on a card: the pane gate's set (controls, bidi, zero-width, tags) plus Hangul
    /// fillers, braille blank, variation selectors and non-breaking / ideographic spaces.
    static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        // The pane gate's set already includes FloatInvisibleScalars (fillers, blanks, variation selectors).
        if FloatNudgeGate.isUnsafe(scalar) || FloatInvisibleScalars.contains(scalar) { return true }
        switch scalar.value {
        case 0x00A0, 0x3000: return true
        default: return false
        }
    }

    /// Unsafe spaces and line breaks become spaces (newlines kept only when asked); every other unsafe scalar
    /// (zero-width, bidi, fillers, controls) is removed, so it cannot split a word. U+FE0F right after an emoji
    /// base stays (FloatInvisibleScalars.isEmojiPresentation). Trimmed.
    static func clean(_ text: String, keepNewlines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for (previous, scalar) in FloatInvisibleScalars.withPrevious(text) {
            if keepNewlines, scalar == "\n" {
                out.append(scalar)
            } else if FloatInvisibleScalars.isEmojiPresentation(scalar, after: previous) {
                out.append(scalar) // ❤️ keeps its emoji look; the base right before it was kept
            } else if isUnsafe(scalar) {
                if scalar.properties.isWhitespace { out.append(" ") }
            } else {
                out.append(scalar)
            }
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One line: unsafe scalars and newlines become spaces, runs of spaces collapse, cut at `max` (with …).
    static func oneLine(_ text: String, max: Int) -> String {
        let flat = clean(text, keepNewlines: false).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
    }

    // MARK: Cites and scoring

    /// One cited memory as `mem cites` reports it.
    struct Cite: Equatable {
        var id: Int
        var found: Bool
        var superseded: Bool
        var owner: Bool
        var logic: Bool
        var mention: Bool
        /// Outcome of a prior proxy decision row: 확인 | 자동 | 변경 | 만료.
        var proxy: String?
        var ts: Date?
        /// The first ~100 characters of the memory, one line, read by Floaterm itself.
        var excerpt: String? = nil
        /// Shared words between the memory text and the question + pick (`mem cites --query-stdin`).
        var overlap: Int = 0
        /// How many words the question + pick has (common words left out).
        var queryTerms: Int = 0
        /// The memory's topic tags that match the question or the card category's words.
        var tagOverlap: Int = 0

        var isVerifiedOwner: Bool { owner || logic }
    }

    /// A 오너결정논리 cite that is about this card: enough shared words, a fair share of the question's words, and a
    /// topic tag that matches the card.
    static func isRelevant(_ cite: Cite) -> Bool {
        cite.logic && cite.overlap >= minOverlap && cite.queryTerms > 0
            && Double(cite.overlap) >= minOverlapShare * Double(cite.queryTerms) - 1e-9 && cite.tagOverlap >= 1
    }

    /// What `mem cites --query-stdin --tag-terms` compares each cited memory with.
    struct CiteQuery: Equatable {
        var text: String
        var tagTerms: String
    }

    static func citeQuery(question: String, pick: String, category: String?) -> CiteQuery {
        CiteQuery(text: question + "\n" + pick,
                  tagTerms: category.flatMap { categoryTerms[$0] }?.joined(separator: " ") ?? "")
    }

    /// `mem cites` JSON → cites by id; nil when it cannot be read (every cite then drops: fail closed).
    static func parseCites(_ data: Data) -> [Int: Cite]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var out: [Int: Cite] = [:]
        for row in rows {
            guard let id = (row["id"] as? NSNumber)?.intValue else { continue }
            let excerpt = (row["excerpt"] as? String).map { oneLine($0, max: maxExcerpt) }
            out[id] = Cite(id: id, found: row["found"] as? Bool ?? false, superseded: row["superseded"] as? Bool ?? true,
                           owner: row["owner"] as? Bool ?? false, logic: row["logic"] as? Bool ?? false,
                           mention: row["mention"] as? Bool ?? false, proxy: row["proxy"] as? String,
                           ts: (row["ts"] as? String).flatMap(date),
                           excerpt: excerpt?.isEmpty == false ? excerpt : nil,
                           overlap: max(0, (row["overlap"] as? NSNumber)?.intValue ?? 0),
                           queryTerms: max(0, (row["query_terms"] as? NSNumber)?.intValue ?? 0),
                           tagOverlap: max(0, (row["tag_overlap"] as? NSNumber)?.intValue ?? 0))
        }
        return out
    }

    /// Kept: live rows with verified owner words (오너 / 오너결정논리) or a prior proxy decision. Everything else
    /// (오너언급 only, superseded, missing, unreadable) is dropped and listed back.
    static func filter(requested: [Int], known: [Int: Cite]?) -> (kept: [Cite], dropped: [Int]) {
        var kept: [Cite] = []
        var dropped: [Int] = []
        for id in requested {
            if let cite = known?[id], cite.found, !cite.superseded, cite.isVerifiedOwner || cite.proxy != nil {
                kept.append(cite)
            } else {
                dropped.append(id)
            }
        }
        return (kept, dropped)
    }

    static func weight(_ cite: Cite) -> Double {
        if cite.logic { return 3 }
        if cite.owner { return 2 }
        switch cite.proxy {
        case "확인": return 2
        case "자동": return 0.7
        case "변경": return -2
        default: return 0
        }
    }

    /// Σ weight × recency (half-life 90 days). A cite without a timestamp counts nothing.
    static func score(_ cites: [Cite], now: Date) -> Double {
        cites.reduce(0) { total, cite in
            guard let ts = cite.ts else { return total }
            let age = max(0, now.timeIntervalSince(ts) / 86400)
            return total + weight(cite) * pow(0.5, age / halfLifeDays)
        }
    }

    static func confidence(_ score: Double) -> Confidence {
        if score >= 3 - 1e-9 { return .high }
        if score >= 1.5 - 1e-9 { return .medium }
        return .low
    }

    // MARK: Guard

    /// Why this request may not run on the timer, or nil. No category → "uncategorized"; a never-auto or unknown
    /// category → that category (fail closed); else a keyword (or a conjugated stem) of a never-auto family in the
    /// question, options, pick, reason, context or topic; then a category outside the safe kinds →
    /// "not_safe_kind" (it always waits for the owner); last, a safe-kind card whose question and options do not
    /// fit its kind → "action_verb" or "off_kind" (`safeKindHold`).
    static func guardHit(_ request: Request, settings: Settings) -> String? {
        guard let category = request.category else { return "uncategorized" }
        if defaultKeywords[category] != nil || settings.extraCategories[category] != nil
            || !plainCategories.contains(category) { return category }
        let parts = [request.question, request.pick, request.reason, request.context ?? "", request.topic ?? ""]
            + request.options
        if hasMixedScript(parts) { return "mixed_script" }
        if hasSpelledJamo(parts) { return "spelled_jamo" }
        let text = GuardText(parts)
        for name in defaultCategories {
            if familyMatchers[name]?.contains(where: { $0.matches(text) }) == true { return name }
        }
        for name in settings.extraCategories.keys.sorted() where defaultKeywords[name] == nil {
            if (settings.extraCategories[name] ?? []).contains(where: { text.contains($0) }) { return name }
        }
        if [amountRegex, koreanAmountRegex].contains(where: { text.matches($0) })
            || bareNumberRegex.firstMatch(in: text.plain, range: NSRange(text.plain.startIndex..., in: text.plain)) != nil {
            return "money"
        }
        if settings.keywords.contains(where: { text.contains($0) }) { return "custom" }
        guard safeCategories.contains(category) else { return "not_safe_kind" }
        return safeKindHold(question: request.question, options: request.options, category: category,
                            others: [request.reason, request.context ?? "", request.topic ?? ""])
    }

    /// A number with a currency next to it (after NFKC: ＄ → $, ￦ → ₩). A bare percent (CPU 80%) is not money;
    /// a percent with a money word (수수료 3%, commission 5%) is caught by the money keywords above.
    /// Any number right before 원 counts (9,900원인데 too): holding by mistake is fine, running by mistake is not.
    /// Grouped numbers (30,000, 9_900), 1+1 offers, and bare numbers of 4 or more digits that do not look like a
    /// date or time (2026-12-05, 2026년) also hold; so does any currency sign other than $ on its own (₩, €, ₿).
    static let amountPattern = #"\$\s*\d|\d\s*\$|[₩€£¥₹₿]"#
        + #"|\d\s*(?:원|만|천|억|조|달러|엔|위안|유로|불|파운드|루피|바트|萬|万|千|億|亿)|[萬万千億亿兆]\s*원"#
        + #"|\d\s*(?:usd|krw|eur|euros?|jpy|gbp|cny|rmb|inr|thb|won|yen|dollars?|bucks?|cents?|pounds?|rupees?|baht|k|m|"#
        + #"bn|thousands?|millions?|billions?)(?![a-z])"#
        + #"|(?<![a-z])(?:usd|krw|eur|jpy|gbp|cny|rmb|inr|thb|won|yen|rs\.?)\s*\d"#
        + #"|\d{1,3}(?:[,_]\d{3})+|(?<!\d)\d\s*\+\s*\d(?!\d)"#

    /// A bare number of 4 or more digits that is not a date or time. Matched in the text as written only:
    /// with punctuation removed, 2026-12-05 would read as one 8-digit number.
    static let bareNumberPattern = #"(?<![\d\-/:.])\d{4,}(?!\d|[\-/:.]\d|\s*년)"#

    /// Amounts in Korean number words: 오백원, 육백 원, 구천구백원, 일억, 삼십억 (a unit word is needed, so 사원 and
    /// 기억 do not count). The unit groups are bounded and possessive, so a long run of number words costs linear
    /// time (each start looks at most 16 groups ahead and never backtracks); a longer amount still matches in its
    /// last 16 groups.
    static let koreanAmountPattern = #"(?:[일이삼사오육칠팔구]?[십백천만억]){1,16}+[일이삼사오육칠팔구]?+\s*+원"#
        + #"|[일이삼사오육칠팔구십백천만]\s*억"#

    /// The text the guard words are matched in: as written (normalized), with punctuation and symbols removed
    /// (삭-제 → 삭제, re-move → remove), with them turned into spaces (force-push → force push), and folded
    /// (de1ete → delete, 결1제 / 결a제 / 결漢제 → 결제, d e l e t e → delete; split pieces joined: dele te,
    /// ref und → delete, refund). `tight` folds the text with punctuation removed (결½제 → 결12제 → 결제).
    struct GuardText {
        var plain: String
        var stripped: String
        var spaced: String
        var folded: String
        var joined: String
        var tight: String
        /// The six forms, and each with its spaces removed (Korean words also match across spaces: 결 제).
        var forms: [String]
        var squeezed: [String]

        init(_ parts: [String]) {
            plain = FloatProxyDecision.guardText(parts)
            stripped = FloatProxyDecision.dropPunctuation(plain, with: nil)
            spaced = FloatProxyDecision.dropPunctuation(plain, with: " ")
            (folded, joined) = FloatProxyDecision.fold(spaced)
            tight = FloatProxyDecision.fold(stripped).0
            var seen: Set<String> = []
            forms = [plain, stripped, spaced, folded, joined, tight].filter { seen.insert($0).inserted }
            var seenSqueezed: Set<String> = []
            squeezed = forms.map { $0.replacingOccurrences(of: " ", with: "") }.filter { seenSqueezed.insert($0).inserted }
        }

        /// One word (settings keywords, private categories), the way `KeywordMatcher` reads it.
        func contains(_ word: String) -> Bool {
            let bare = word.hasSuffix("*") ? String(word.dropLast()) : word
            if bare.unicodeScalars.contains(where: FloatProxyDecision.isPunctuation) {
                return FloatProxyDecision.matches(word, in: plain)
            }
            let needle = FloatProxyDecision.guardText([word])
            if !needle.isEmpty, !needle.unicodeScalars.allSatisfy(\.isASCII) {
                let squeezedNeedle = needle.replacingOccurrences(of: " ", with: "")
                return forms.contains { $0.contains(needle) }
                    || (!squeezedNeedle.isEmpty && squeezed.contains { $0.contains(squeezedNeedle) })
            }
            return forms.contains { FloatProxyDecision.matches(word, in: $0) }
        }

        /// A pattern in the text as written, with punctuation removed, or folded.
        func matches(_ regex: NSRegularExpression) -> Bool {
            [plain, stripped, folded, tight].contains { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        }
    }

    /// A never-auto family's words, compiled once (`familyMatchers`): Korean words as substrings (also across
    /// spaces), a few Korean words only at the start of a word (이자 is not in 줄이자, 인하 not in 승인하자),
    /// Korean stems in their conjugations, ASCII words as one regex, words with punctuation in the text as
    /// written only, and the family's extra patterns.
    enum KeywordMatcher {
        case korean(String, squeezed: String)
        case koreanWordStart(NSRegularExpression)
        case stems([KoreanForm])
        case ascii(NSRegularExpression, plainOnly: Bool)
        case pattern(NSRegularExpression)

        func matches(_ text: GuardText) -> Bool {
            switch self {
            case .korean(let needle, let squeezed):
                return text.forms.contains { $0.range(of: needle, options: .literal) != nil }
                    || text.squeezed.contains { $0.range(of: squeezed, options: .literal) != nil }
            case .koreanWordStart(let regex):
                return text.forms.contains { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            case .stems(let forms):
                return forms.contains { form in
                    [text.plain, text.stripped, text.folded, text.tight].contains { form.occurs(in: $0) }
                        || (form.next == nil && text.squeezed.contains { form.occurs(in: $0) })
                }
            case .ascii(let regex, let plainOnly):
                return (plainOnly ? [text.plain] : text.forms).contains {
                    regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                }
            case .pattern(let regex):
                return text.matches(regex)
            }
        }
    }

    /// Korean family words that count only at the start of a word.
    static let koreanWordStartWords: Set<String> = ["이자", "인하"]

    /// Compiles a pattern fixed in code. A pattern that does not compile matches everything (fail closed: the
    /// card holds); the unit tests compile every one.
    static func regex(_ pattern: String) -> NSRegularExpression {
        (try? NSRegularExpression(pattern: pattern)) ?? matchAll
    }

    static let matchAll: NSRegularExpression = {
        guard let all = try? NSRegularExpression(pattern: "(?:)") else { preconditionFailure("empty pattern") }
        return all
    }()

    /// The matchers of a list of words (and stems and patterns), built once per family.
    static func keywordMatchers(_ words: [String], stems: [String] = [], patterns: [String] = []) -> [KeywordMatcher] {
        var out: [KeywordMatcher] = []
        var asciiBodies: [String] = []
        var punctBodies: [String] = []
        for word in words {
            var needle = guardText([word])
            guard !needle.isEmpty else { continue }
            if !needle.unicodeScalars.allSatisfy(\.isASCII) {
                if koreanWordStartWords.contains(needle) {
                    out.append(.koreanWordStart(regex("(?<![가-힣])" + NSRegularExpression.escapedPattern(for: needle))))
                } else {
                    out.append(.korean(needle, squeezed: needle.replacingOccurrences(of: " ", with: "")))
                }
                continue
            }
            let stem = needle.hasSuffix("*")
            if stem { needle.removeLast() }
            guard !needle.isEmpty else { continue }
            let body = stem ? NSRegularExpression.escapedPattern(for: needle) : inflected(needle) + "(?![a-z0-9])"
            if needle.unicodeScalars.contains(where: isPunctuation) { punctBodies.append(body) } else { asciiBodies.append(body) }
        }
        if !asciiBodies.isEmpty {
            out.append(.ascii(regex("(?<![a-z0-9])(?:" + asciiBodies.joined(separator: "|") + ")"), plainOnly: false))
        }
        if !punctBodies.isEmpty {
            out.append(.ascii(regex("(?<![a-z0-9])(?:" + punctBodies.joined(separator: "|") + ")"), plainOnly: true))
        }
        if !stems.isEmpty { out.append(.stems(stems.flatMap(koreanStemForms))) }
        out += patterns.map { .pattern(regex($0)) }
        return out
    }

    /// Every never-auto family, compiled once.
    static let familyMatchers: [String: [KeywordMatcher]] = Dictionary(uniqueKeysWithValues: defaultKeywords.map { name, words in
        (name, keywordMatchers(words, stems: defaultStems[name] ?? [], patterns: defaultPatterns[name] ?? []))
    })

    static let amountRegex = regex(amountPattern)
    static let koreanAmountRegex = regex(koreanAmountPattern)
    static let bareNumberRegex = regex(bareNumberPattern)

    // MARK: Korean conjugation

    /// One written form of a Korean stem: matches where `text` occurs, followed by one of `next` (nil: anything).
    struct KoreanForm: Equatable {
        var text: String
        var next: Set<Character>?

        func occurs(in haystack: String) -> Bool { firstRange(in: haystack) != nil }

        func firstRange(in haystack: String) -> Range<String.Index>? {
            var from = haystack.startIndex
            // Literal: both sides are already normalized (guardText), and a syllable never matches part of another.
            while from < haystack.endIndex,
                  let range = haystack.range(of: text, options: .literal, range: from..<haystack.endIndex) {
                guard let next else { return range }
                if range.upperBound < haystack.endIndex, next.contains(haystack[range.upperBound]) { return range }
                from = haystack.index(after: range.lowerBound)
            }
            return nil
        }
    }

    /// Final consonants (jongseong index) a verb stem takes when conjugated: ㄴ (끈다), ㄹ (끌게), ㅁ (멈춤),
    /// ㅂ (끕시다), ㅆ (없앴다). Not every final: 끝 (끄 + ㅌ) is another word.
    static let conjugationFinals: [Int] = [4, 8, 16, 17, 20]

    /// What may follow a one-syllable stem's form, by its final (none, ㄴ, ㄹ, ㅂ): a short stem alone would
    /// match too much (연말 is not 열, 미팅 is not 밀, 열 시 is ten o'clock).
    static let shortStemEndings: [Int: Set<Character>] = [
        0: Set("자고면죠지기세시는니려라래게냐나던든며겠요"),
        4: Set("다"),
        8: Set("까게께래지거걸"),
        17: Set("시니"),
    ]
    /// After a one-syllable stem that itself ends in ㄹ (열, 풀, 밀): 열어, 열자, 열고, 풀죠, 밀기 too.
    static let shortRieulStemEndings: Set<Character> = Set("어자까고면죠지기게께래려거걸았었")

    /// The forms of a Korean verb stem with every conjugation final on its last syllable (initial and vowel
    /// fixed). A stem ending in a vowel also matches as written; one ending in ㄹ takes ㄹ, ㄴ or ㅂ (풀 → 풀죠,
    /// 푼다, 풉시다); any other final stays as written. One-syllable stems need an ending after them.
    static func koreanStemForms(_ stem: String) -> [KoreanForm] {
        let syllables = Array(stem)
        guard let last = syllables.last, let scalar = last.unicodeScalars.first, last.unicodeScalars.count == 1,
              (0xAC00...0xD7A3).contains(scalar.value) else { return [KoreanForm(text: stem, next: nil)] }
        let index = Int(scalar.value) - 0xAC00
        let base = index - index % 28
        let final = index % 28
        let prefix = String(syllables.dropLast())
        func form(_ t: Int) -> String {
            prefix + (Unicode.Scalar(UInt32(0xAC00 + base + t)).map { String(Character($0)) } ?? "")
        }
        let short = syllables.count == 1
        switch final {
        case 0:
            return ([0] + conjugationFinals).compactMap { t in
                guard short else { return KoreanForm(text: form(t), next: nil) }
                return shortStemEndings[t].map { KoreanForm(text: form(t), next: $0) }
            }
        case 8:
            return [8, 4, 17].map { t in
                guard short else { return KoreanForm(text: form(t), next: nil) }
                return KoreanForm(text: form(t), next: t == 8 ? shortRieulStemEndings : shortStemEndings[t])
            }
        default:
            return [KoreanForm(text: stem, next: nil)]
        }
    }

    /// Look-alike digits inside Latin words (de1ete, d3lete).
    static let leetDigits: [Character: Character] = ["0": "o", "1": "l", "3": "e", "4": "a", "5": "s", "7": "t"]

    /// (folded, joined) from a form of the text: anything that is not Hangul sitting between two Hangul
    /// syllables of one word dropped (결1제, 결a제, 결漢제, 결々제 → 결제), digits inside a Latin word read as
    /// letters (`folded`, which also joins runs of single Latin letters); and each pair of neighboring Latin
    /// pieces, one of them 1–3 letters long, written together (`joined`, pieces only: res tart → restart).
    static func fold(_ spaced: String) -> (String, String) {
        func isLatin(_ c: Character) -> Bool { c.isASCII && c.isLetter }
        func isHangul(_ c: Character) -> Bool { c.unicodeScalars.first.map { (0xAC00...0xD7A3).contains($0.value) } ?? false }
        var words: [String] = []
        for token in spaced.split(separator: " ").map(String.init) {
            var chars = Array(token)
            if chars.contains(where: isLatin), chars.contains(where: \.isNumber) {
                chars = chars.map { isLatin($0) ? $0 : (leetDigits[$0] ?? $0) }
            }
            var out: [Character] = []
            var i = 0
            while i < chars.count {
                if !isHangul(chars[i]), let last = out.last, isHangul(last) {
                    // A run wedged between two Hangul syllables is dropped.
                    var j = i
                    while j < chars.count, !isHangul(chars[j]) { j += 1 }
                    if j < chars.count {
                        i = j
                        continue
                    }
                }
                out.append(chars[i])
                i += 1
            }
            words.append(String(out))
        }
        // d e l e t e → delete: a run of two or more single Latin letters is written together.
        var folded: [String] = []
        var run = ""
        for word in words + [""] {
            if word.count == 1, isLatin(word.first!) {
                run += word
                continue
            }
            if !run.isEmpty { folded.append(run) }
            run = ""
            if !word.isEmpty { folded.append(word) }
        }
        var pairs: [String] = []
        for i in 0..<max(0, words.count - 1) {
            let a = words[i], b = words[i + 1]
            guard a.allSatisfy(isLatin), b.allSatisfy(isLatin), min(a.count, b.count) <= 3 else { continue }
            pairs.append(a + b)
        }
        return (folded.joined(separator: " "), pairs.joined(separator: " "))
    }

    static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func dropPunctuation(_ text: String, with replacement: Unicode.Scalar?) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isPunctuation(scalar) {
                if let replacement { out.append(replacement) }
            } else {
                out.append(scalar)
            }
        }
        return String(out).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// Cyrillic, Greek and other look-alike letters folded to the Latin letter they imitate.
    static let confusables: [Unicode.Scalar: Unicode.Scalar] = [
        "а": "a", "в": "b", "е": "e", "ё": "e", "к": "k", "м": "m", "н": "h", "о": "o", "р": "p", "с": "c", "т": "t",
        "у": "y", "х": "x", "і": "i", "ї": "i", "ј": "j", "ѕ": "s", "ԁ": "d", "һ": "h", "ӏ": "l", "ԛ": "q", "ԝ": "w",
        "ɡ": "g", "α": "a", "β": "b", "ε": "e", "η": "n", "ι": "i", "κ": "k", "ν": "v", "ο": "o", "ρ": "p", "τ": "t",
        "υ": "u", "χ": "x", "ω": "w", "ı": "i", "ȷ": "j", "ł": "l", "ø": "o", "đ": "d", "ħ": "h",
        // Small capitals (ᴅᴇʟᴇᴛᴇ, ʀᴇꜰᴜɴᴅ).
        "ᴀ": "a", "ʙ": "b", "ᴄ": "c", "ᴅ": "d", "ᴇ": "e", "ꜰ": "f", "ɢ": "g", "ʜ": "h", "ɪ": "i", "ᴊ": "j", "ᴋ": "k",
        "ʟ": "l", "ᴍ": "m", "ɴ": "n", "ᴏ": "o", "ᴘ": "p", "ǫ": "q", "ʀ": "r", "ꜱ": "s", "ᴛ": "t", "ᴜ": "u", "ᴠ": "v",
        "ᴡ": "w", "ʏ": "y", "ᴢ": "z",
        // Lisu letters shaped like Latin ones (ꓒelete).
        "ꓐ": "b", "ꓑ": "p", "ꓒ": "d", "ꓓ": "d", "ꓔ": "t", "ꓖ": "g", "ꓗ": "k", "ꓙ": "j", "ꓚ": "c", "ꓜ": "z", "ꓝ": "f",
        "ꓟ": "m", "ꓠ": "n", "ꓡ": "l", "ꓢ": "s", "ꓣ": "r", "ꓦ": "v", "ꓧ": "h", "ꓪ": "w", "ꓫ": "x", "ꓬ": "y", "ꓮ": "a",
        "ꓰ": "e", "ꓲ": "i", "ꓳ": "o", "ꓴ": "u",
    ]

    /// Letters of scripts used to imitate Latin ones (Cyrillic, Greek, Armenian, Cherokee, IPA, small capitals,
    /// Lisu).
    private static func isLookalikeScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0250...0x02AF, 0x0370...0x03FF, 0x0400...0x052F, 0x0530...0x058F, 0x13A0...0x13FF, 0x1D00...0x1DBF,
             0x1F00...0x1FFF, 0xA4D0...0xA4FF, 0xA720...0xA7FF, 0xAB70...0xABBF:
            return scalar.properties.isAlphabetic
        default:
            return false
        }
    }

    /// A word mixing Latin letters with look-alike letters of another script ("dеlete" with a Cyrillic е).
    static func hasMixedScript(_ parts: [String]) -> Bool {
        let text = parts.joined(separator: " ").precomposedStringWithCompatibilityMapping
        let words = text.unicodeScalars.split { $0.properties.isWhitespace || isPunctuation($0) }
        return words.contains { word in
            word.contains { $0.isASCII && $0.properties.isAlphabetic }
                && word.contains { isLookalikeScript($0) || $0.value == 0x0131 || $0.value == 0x0237 }
        }
    }

    /// NFKC, lowercased, look-alike letters folded to Latin; spaces of any kind and controls become one space;
    /// invisible scalars (zero-width, format, fillers, variation selectors) are removed, so they cannot split a keyword.
    static func guardText(_ parts: [String]) -> String {
        // Decompose first so combining marks can be dropped (결͏제, 삭́제, délete → 결제, 삭제, delete); Hangul
        // syllables decompose into jamo letters, not marks, and compose back unchanged. Enclosed CJK letters
        // (㈎) are dropped before that: NFKC would turn 삭㈎제 into 삭(가)제.
        var unenclosed = String.UnicodeScalarView()
        for scalar in parts.joined(separator: "\n").unicodeScalars where !isEnclosed(scalar) { unenclosed.append(scalar) }
        var bare = String.UnicodeScalarView()
        for scalar in String(unenclosed).decomposedStringWithCompatibilityMapping.unicodeScalars
        where !isJoiningMark(scalar) {
            bare.append(scalar)
        }
        let joined = String(bare).precomposedStringWithCompatibilityMapping.lowercased()
        var out = String.UnicodeScalarView()
        for scalar in joined.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) {
                out.append(" ")
            } else if isUnsafe(scalar) || scalar.properties.generalCategory == .format {
                continue
            } else {
                out.append(confusables[scalar] ?? scalar)
            }
        }
        return String(out).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// Enclosed CJK letters and months (㈎, ㉮, ㈀, ㋀). Enclosed Latin letters and digits (ⓐ, ①) are left to
    /// NFKC, which reads them as the plain letter.
    static func isEnclosed(_ scalar: Unicode.Scalar) -> Bool {
        (0x3200...0x32FF).contains(scalar.value)
    }

    /// Combining marks (nonspacing, spacing, enclosing) and the Arabic tatweel: they attach to the letter before
    /// them, so inside a keyword they only split it.
    static func isJoiningMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: return true
        default: return scalar.value == 0x0640
        }
    }

    /// A loose Hangul letter: a keyword spelled out letter by letter (ㅅㅏㄱㅈㅔ, ﾵￂﾡﾸￇ) or one letter wedged into
    /// a word (지ㅇ워, 결ᆢ제). Compatibility and half-width jamo count as written; conjoining jamo count when NFKC
    /// leaves them unjoined (decomposed text composes back and does not count). Fillers do not count here (they
    /// are removed as invisible).
    static func hasSpelledJamo(_ parts: [String]) -> Bool {
        let text = parts.joined(separator: " ")
        let fillers: Set<UInt32> = [0x115F, 0x1160, 0x3164, 0xFFA0]
        if text.unicodeScalars.contains(where: {
            ((0x3131...0x318E).contains($0.value) || (0xFFA1...0xFFDC).contains($0.value)) && !fillers.contains($0.value)
        }) { return true }
        return text.precomposedStringWithCompatibilityMapping.unicodeScalars.contains {
            ((0x1100...0x11FF).contains($0.value) || (0xA960...0xA97F).contains($0.value)
                || (0xD7B0...0xD7FF).contains($0.value)) && !fillers.contains($0.value)
        }
    }

    static func matches(_ word: String, in text: String) -> Bool {
        var needle = guardText([word])
        guard !needle.isEmpty else { return false }
        guard needle.unicodeScalars.allSatisfy(\.isASCII) else {
            if text.contains(needle) { return true }
            let squeezed = needle.replacingOccurrences(of: " ", with: "")
            return !squeezed.isEmpty && text.replacingOccurrences(of: " ", with: "").contains(squeezed)
        }
        let stem = needle.hasSuffix("*")
        if stem { needle.removeLast() }
        guard !needle.isEmpty else { return false }
        let body = stem ? NSRegularExpression.escapedPattern(for: needle) : inflected(needle)
        return text.range(of: "(?<![a-z0-9])" + body + (stem ? "" : "(?![a-z0-9])"), options: .regularExpression) != nil
    }

    /// An ASCII word with its inflections, as a regex group: s/es/ed/d/ing; a doubled last consonant before
    /// ed/ing after one vowel (stop → stopped, stopping; ban → banned; format → formatting); a dropped final e
    /// before ed/ing (wipe → wiping); y → ies/ied (deny → denies). Not -er (offer, banner are other words).
    static func inflected(_ word: String) -> String {
        let escaped = NSRegularExpression.escapedPattern(for: word)
        var forms = [escaped + "(?:s|es|ed|d|ing)?"]
        let chars = Array(word)
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        if chars.count >= 2, let last = chars.last, last.isLetter, !vowels.contains(last), !"hwxy".contains(last),
           vowels.contains(chars[chars.count - 2]) {
            forms.append(escaped + NSRegularExpression.escapedPattern(for: String(last)) + "(?:ed|ing)")
        }
        if chars.count >= 3, chars.last == "e", chars[chars.count - 2] != "e" {
            forms.append(NSRegularExpression.escapedPattern(for: String(chars.dropLast())) + "(?:ing|ed)")
        }
        if chars.count >= 3, chars.last == "y", !vowels.contains(chars[chars.count - 2]) {
            forms.append(NSRegularExpression.escapedPattern(for: String(chars.dropLast())) + "(?:ies|ied)")
        }
        return "(?:" + forms.joined(separator: "|") + ")"
    }

    // MARK: Safe kinds

    /// An action-verb group compiled once: its ASCII forms as one whole-word regex (with inflections), its Korean
    /// forms (as written, and each stem in its conjugations).
    struct VerbGroup {
        var name: String
        var ascii: NSRegularExpression?
        var korean: [KoreanForm]
    }

    static let verbGroups: [VerbGroup] = actionVerbs.keys.sorted().map { name in
        let words = actionVerbs[name] ?? []
        let ascii = words.filter { $0.unicodeScalars.allSatisfy(\.isASCII) }
        let korean = words.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }.map { KoreanForm(text: $0, next: nil) }
            + (actionStems[name] ?? []).flatMap(koreanStemForms)
        return VerbGroup(name: name, ascii: ascii.isEmpty ? nil : regex("^(?:" + ascii.map(inflected).joined(separator: "|") + ")$"),
                         korean: korean)
    }

    /// A safe kind compiled once: ASCII anchors as one whole-word regex, Korean anchors as words; the kind's
    /// values (`kindValues`) the same way, Korean ones together with the anchors (파란색, 위쪽으로).
    struct KindMatcher {
        var kind: SafeKind
        var ascii: NSRegularExpression?
        var korean: [String]
        var asciiValues: Set<String> = []
        var koreanValues: [String] = []
    }

    static let kindMatchers: [String: KindMatcher] = Dictionary(uniqueKeysWithValues: safeKinds.map { name, kind in
        let ascii = kind.anchors.filter { $0.unicodeScalars.allSatisfy(\.isASCII) }
        let korean = kind.anchors.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }
        let values = kindValues[name] ?? []
        return (name, KindMatcher(kind: kind,
                                  ascii: ascii.isEmpty ? nil : regex("^(?:" + ascii.map(inflected).joined(separator: "|") + ")$"),
                                  korean: korean,
                                  asciiValues: Set(values.filter { $0.unicodeScalars.allSatisfy(\.isASCII) }),
                                  koreanValues: korean + values.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }))
    })

    /// Particles a Korean anchor or filler may carry (회의를, 내일로, 제목으로는).
    static let particles: [String] = ["", "을", "를", "이", "가", "은", "는", "도", "로", "으로", "에", "에서", "의", "와", "과",
                                      "랑", "이랑", "만", "까지", "부터", "하고", "이나", "나", "처럼", "보다", "쯤", "만큼",
                                      "엔", "에는", "으로는", "로는", "마다", "들", "들을", "들이", "들은", "들도", "들의", "요"]

    /// Syllables that may follow a Korean verb inside its word (옮길까요, 바꿔주세요, 미뤄도될까): anything else
    /// there is another word written together with it (줄이고캐시도).
    static let verbEndings: Set<Character> = Set("자까고면죠지기세시는니려라래게께냐나던든며겠요도어아다야서줘주봐볼버렸었았했해할하한함합될돼됨된두놓을은걸거네데쇼습읍셔드립")

    static let asciiFillers: Set<String> = Set(verbFillers.filter { $0.unicodeScalars.allSatisfy(\.isASCII) })
    static let koreanFillers: [String] = verbFillers.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }
    static let asciiTimeWords: Set<String> = Set(timeWords.filter { $0.unicodeScalars.allSatisfy(\.isASCII) })
    static let koreanTimeWords: [String] = timeWords.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }

    /// A number, time or date (3시로, 3시반에, 12월, 15, 3pm, 2nd) or an option label (b안으로): nothing else
    /// written after the digits (2번서버로 is not one).
    static let valueWordRegex = regex(#"^(?:\d{1,4}(?:[.:/]\d{1,4})*(?:시간|시|분기|분|초|일|월|주|년|번째|번|차|회|개|pm|am|h|m|st|nd|rd|th)?"#
        + #"(?:반)?|[a-z]\d?(?:안)?)(?:쯤|에|로|으로|까지|부터|에서|은|는|도|이|가|을|를|의|이나|나|씩|정도)?$"#)
    /// The same, times and dates only (no option labels).
    static let timeValueRegex = regex(#"^\d{1,4}(?:[.:/]\d{1,4})*(?:시간|시|분|일|월|주|년|pm|am|h|st|nd|rd|th)?(?:반)?"#
        + #"(?:쯤|에|로|으로|까지|부터|은|는|도|이|가|을|를|의)?$"#)

    static let systemNounKorean: [String] = systemNouns.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }
    static let systemNounRegex = regex("(?<![a-z])(?:" + systemNouns.filter { $0.unicodeScalars.allSatisfy(\.isASCII) }
        .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")(?:s|es)?(?![a-z])")
    static let postingStopKorean: [String] = postingStopWords.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }
    static let postingStopRegex = regex("(?<![a-z])(?:" + postingStopWords.filter { $0.unicodeScalars.allSatisfy(\.isASCII) }
        .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")(?:s|es)?(?![a-z])")

    static func fullMatch(_ regex: NSRegularExpression?, _ token: String) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil
    }

    static func found(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// `text` is made of `words` written together (any number, at least one), then one particle.
    static func isCompound(_ text: String, of words: [String]) -> Bool {
        for particle in particles where text.hasSuffix(particle) {
            let base = Array(text.dropLast(particle.count))
            guard !base.isEmpty else { continue }
            var reach = [Bool](repeating: false, count: base.count + 1)
            reach[0] = true
            for i in 0..<base.count where reach[i] {
                for word in words where word.count <= base.count - i && String(base[i..<(i + word.count)]) == word {
                    reach[i + word.count] = true
                }
            }
            if reach[base.count] { return true }
        }
        return false
    }

    static func tokens(_ part: String) -> [String] {
        dropPunctuation(guardText([part]), with: " ").split(separator: " ").map(String.init)
    }

    static func isAnchor(_ token: String, _ kind: KindMatcher) -> Bool {
        token.unicodeScalars.allSatisfy(\.isASCII) ? fullMatch(kind.ascii, token) : isCompound(token, of: kind.korean)
    }

    static func isFiller(_ token: String) -> Bool {
        token.unicodeScalars.allSatisfy(\.isASCII) ? asciiFillers.contains(token) : isCompound(token, of: koreanFillers)
    }

    static func isValueWord(_ token: String) -> Bool { fullMatch(valueWordRegex, token) }

    static func isTimeWord(_ token: String) -> Bool {
        if fullMatch(timeValueRegex, token) { return true }
        return token.unicodeScalars.allSatisfy(\.isASCII) ? asciiTimeWords.contains(token)
            : isCompound(token, of: koreanTimeWords)
    }

    /// A value of the kind (a color, a side, a size, a length; 파란색으로, 위쪽).
    static func isKindValue(_ token: String, _ kind: KindMatcher) -> Bool {
        token.unicodeScalars.allSatisfy(\.isASCII) ? kind.asciiValues.contains(token)
            : isCompound(token, of: kind.koreanValues)
    }

    /// A word a safe-kind question or option may be made of besides its verbs: a word of the kind, a value of
    /// the kind, a small word (`verbFillers`), or a number, time or date.
    static func isPlainWord(_ token: String, _ kind: KindMatcher) -> Bool {
        isAnchor(token, kind) || isFiller(token) || isValueWord(token) || isKindValue(token, kind)
    }

    /// Last syllables of a Korean predicate (알려줄까, 넘기자, 해줘, 할래, 하죠, 합시다, 보내세요).
    static let predicateEndings: Set<Character> = Set("까자죠줘해래라요냐다게지셈")

    /// A word outside the lists that reads as a verb: a Korean word ending like a predicate, or any ASCII word
    /// (sign, fire, leak). Only names the hold reason: every word outside the lists holds either way.
    static func looksLikeVerb(_ token: String) -> Bool {
        guard let last = token.last else { return false }
        if token.unicodeScalars.allSatisfy(\.isASCII) { return token.contains(where: \.isLetter) }
        return predicateEndings.contains(last)
    }

    /// The action-verb groups in one word, and where its first Korean verb form sits (for `isBareVerb`).
    struct VerbHits {
        var groups: Set<String> = []
        var korean: Range<String.Index>?
    }

    static func verbHits(_ token: String) -> VerbHits {
        var out = VerbHits()
        let ascii = token.unicodeScalars.allSatisfy(\.isASCII)
        for group in verbGroups {
            if ascii {
                if fullMatch(group.ascii, token) { out.groups.insert(group.name) }
                continue
            }
            for form in group.korean {
                guard let range = form.firstRange(in: token) else { continue }
                out.groups.insert(group.name)
                if let span = out.korean, span.lowerBound < range.lowerBound
                    || (span.lowerBound == range.lowerBound && span.upperBound >= range.upperBound) { continue }
                out.korean = range
            }
        }
        return out
    }

    /// A Korean verb word with nothing else written into it: before the verb only the kind's words (회의옮기자),
    /// after it only endings (옮길까요). `anchored` is set when a kind word sits before it.
    static func isBareVerb(_ token: String, _ hits: VerbHits, _ kind: KindMatcher, anchored: inout Bool) -> Bool {
        guard let span = hits.korean else { return true }
        let before = String(token[..<span.lowerBound])
        if !before.isEmpty {
            guard isCompound(before, of: kind.korean) else { return false }
            anchored = true
        }
        return token[span.upperBound...].allSatisfy { verbEndings.contains($0) }
    }

    /// A system, data, publishing or outside word anywhere in these parts (`systemNouns`).
    static func hasSystemNoun(_ parts: [String]) -> Bool {
        var text = guardText(parts)
        for lookalike in systemNounLookalikes { text = text.replacingOccurrences(of: lookalike, with: " ") }
        let spaced = dropPunctuation(text, with: " ")
        let squeezed = spaced.replacingOccurrences(of: " ", with: "")
        let folded = fold(spaced).0
        return systemNounKorean.contains { noun in [spaced, squeezed, folded].contains { $0.contains(noun) } }
            || [spaced, dropPunctuation(text, with: nil), folded].contains { found(systemNounRegex, in: $0) }
    }

    /// A posting card in the schedule kind (올릴까, 게시, 예약, post, publish, schedule) runs only as a pick
    /// between times: every option is a time or date (오후 3시, 15:00, 내일 아침), the question has nothing but
    /// the posting verb (nothing else written into it: no sending verb, 올려공유할까 holds), the thing posted
    /// (영상, 글, post), times and small words, and no stop word (`postingStopWords`) in any field.
    static func postingFits(question: [String], options: [[String]], others: [[String]], kind: KindMatcher) -> Bool {
        let all = question + options.joined() + others.joined()
        if all.contains(where: { $0 == "새" || ($0.hasPrefix("새") && !$0.hasPrefix("새벽")) }) { return false }
        let joined = all.joined(separator: " ")
        if postingStopKorean.contains(where: { joined.contains($0) || joined.replacingOccurrences(of: " ", with: "").contains($0) })
            || found(postingStopRegex, in: joined) { return false }
        guard options.allSatisfy({ !$0.isEmpty && $0.allSatisfy(isTimeWord) }) else { return false }
        return question.allSatisfy { token in
            let hit = verbHits(token)
            if !hit.groups.isEmpty {
                var anchored = false
                return hit.groups.contains("post") && hit.groups.isSubset(of: ["post", "raise"])
                    && isBareVerb(token, hit, kind, anchored: &anchored)
            }
            return isFiller(token) || isTimeWord(token) || isAnchor(token, kind)
                || (token.unicodeScalars.allSatisfy(\.isASCII) ? postObjects.contains(token) : isCompound(token, of: postObjects))
        }
    }

    /// Why a safe-kind card may not run on the timer, or nil when it fits its kind. Fail closed, anything unclear
    /// holds:
    /// - Every part (the question and each option) is made of plain words (`isPlainWord`: words and values of
    ///   the kind, small words, numbers, times, dates) and the kind's allowed verbs; nothing else, verb or not.
    /// - "off_kind": no action verb, and a system word (`systemNouns`) anywhere in the question or options, a
    ///   word outside the plain words that does not read as a verb, or no word of the kind at all (a schedule
    ///   card may instead have a question of only times, dates, numbers and fillers).
    /// - "action_verb": a Korean verb split by spaces (바 꿔); a verb that shows only once punctuation, look-alike
    ///   digits, wedged letters or split pieces are undone (pub-lish, s3nd, 보1내자, 옮a길까, sha re); a system
    ///   word with a verb; a verb of a group the kind does not allow; a word outside the plain words in a card
    ///   with a verb, or one that reads as a verb (`looksLikeVerb`: 넘겨줄까, sign); a verb part with no word of
    ///   the kind (an option of only the verb and fillers follows the question when the question fit the same
    ///   verb). Posting in schedule: see `postingFits`.
    static func safeKindHold(question: String, options: [String], category: String, others: [String] = []) -> String? {
        guard let kind = kindMatchers[category] else { return "not_safe_kind" }
        let parts = [question] + options
        let tokenized = parts.map(tokens)
        // A Korean verb split around a one-letter piece (바 꿔, 옮 기자) is split on purpose.
        func isSyllable(_ token: String) -> Bool {
            token.count == 1 && token.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
        }
        for tokens in tokenized where tokens.count > 1 {
            for i in 0..<(tokens.count - 1) where isSyllable(tokens[i]) || isSyllable(tokens[i + 1]) {
                let pair = tokens[i] + tokens[i + 1]
                if koreanVerbTexts.contains(where: { pair.contains($0) && !tokens[i].contains($0) && !tokens[i + 1].contains($0) }) {
                    return "action_verb"
                }
            }
        }
        let hits = tokenized.map { $0.map(verbHits) }
        // A verb that shows only in the folded forms is hidden on purpose.
        for (p, part) in parts.enumerated() {
            let base = Set(hits[p].flatMap(\.groups))
            let text = GuardText([part])
            for form in [text.stripped, text.folded, text.joined, text.tight] {
                for token in form.split(separator: " ") where !verbHits(String(token)).groups.isSubset(of: base) {
                    return "action_verb"
                }
            }
        }
        let hasVerb = hits.joined().contains { !$0.groups.isEmpty }
        if hasSystemNoun(parts) { return hasVerb ? "action_verb" : "off_kind" }
        // A part (the question or one option) with no listed verb is made of plain words only: a verb missing
        // from the lists (넘겨줄까, sign, fire) must not pass as no verb at all.
        for (p, tokens) in tokenized.enumerated() where !hits[p].contains(where: { !$0.groups.isEmpty }) {
            let stray = tokens.filter { !isPlainWord($0, kind) }
            if stray.isEmpty { continue }
            return hasVerb || stray.contains(where: looksLikeVerb) ? "action_verb" : "off_kind"
        }
        guard hasVerb else {
            if tokenized.joined().contains(where: { isAnchor($0, kind) }) { return nil }
            // Schedule without a schedule word: only a question made of times and small words (몇 시에 할까, 2026년).
            let onlyTimes = category == "schedule" && tokenized[0].contains(where: isTimeWord)
                && tokenized[0].allSatisfy { isTimeWord($0) || isFiller($0) || isValueWord($0) }
            return onlyTimes ? nil : "off_kind"
        }
        var fitted: Set<String> = []
        for (p, tokens) in tokenized.enumerated() where hits[p].contains(where: { !$0.groups.isEmpty }) {
            var groups = Set(hits[p].flatMap(\.groups))
            if category == "schedule", groups.contains("post") {
                guard postingFits(question: tokenized[0], options: Array(tokenized.dropFirst()), others: others.map { FloatProxyDecision.tokens($0) },
                                  kind: kind) else {
                    return "action_verb"
                }
                continue
            }
            var anchored = false
            for (token, hit) in zip(tokens, hits[p]) {
                if isAnchor(token, kind) {
                    anchored = true
                    continue
                }
                if hit.groups.isEmpty {
                    if isPlainWord(token, kind) || verbAdverbs.contains(token) { continue }
                    return "action_verb"
                }
                // 올리 is raise or post; outside schedule a word that is also another verb is that verb.
                var tokenGroups = hit.groups
                if tokenGroups.count > 1 { tokenGroups.remove("post") }
                guard tokenGroups.isSubset(of: kind.kind.verbs), isBareVerb(token, hit, kind, anchored: &anchored) else {
                    return "action_verb"
                }
            }
            groups.remove("post")
            if anchored {
                if p == 0 { fitted.formUnion(groups) }
                continue
            }
            // An option of only the verb, fillers and plain values follows the question.
            if p > 0, groups.isSubset(of: fitted) { continue }
            return "action_verb"
        }
        return nil
    }

    /// Every Korean verb text (as written and each stem form), for the split-verb check. The forms of 줄이 are
    /// left out: 한 줄 이내 is not a verb.
    static let koreanVerbTexts: [String] = Array(Set(verbGroups.flatMap { $0.korean.map(\.text) }))
        .filter { !$0.hasPrefix("줄이") && !$0.hasPrefix("줄인") && !$0.hasPrefix("줄일") && !$0.hasPrefix("줄임")
                  && !$0.hasPrefix("줄입") && !$0.hasPrefix("줄였") }

    // MARK: Assessment

    struct Assessment: Equatable {
        var kept: [Cite]
        var dropped: [Int]
        var confidence: Confidence
        var mode: Mode
        /// Why it holds (nil = auto).
        var reason: String?
    }

    /// auto only when nothing holds it: on, a plain category the owner allows on the timer, no guarded words, medium+
    /// confidence, a kept 오너결정논리 cite about this card (isRelevant), no 변경 history on the topic, nothing like a
    /// card held recently, and a channel that reaches the owner. Run when posting and again before the timer runs it.
    static func assess(_ request: Request, known: [Int: Cite]?, settings: Settings, channels: Bool,
                       changedBefore: Bool, similarToHeld: Bool = false, now: Date) -> Assessment {
        let filtered = filter(requested: request.cites, known: known)
        let confidence = confidence(score(filtered.kept, now: now))
        let logic = filtered.kept.filter(\.logic)
        let reason: String?
        if !settings.enabled {
            reason = "disabled"
        } else if let hit = guardHit(request, settings: settings) {
            reason = "category:" + hit
        } else if let category = request.category, !settings.autoCategories.contains(category) {
            reason = "not_auto:" + category
        } else if confidence == .low {
            reason = "low_confidence"
        } else if logic.isEmpty {
            reason = "no_logic_cite"
        } else if !logic.contains(where: isRelevant) {
            reason = "low_relevance"
        } else if changedBefore {
            reason = "changed_before"
        } else if similarToHeld {
            reason = "similar_to_held"
        } else if !channels {
            reason = "no_channel"
        } else {
            reason = nil
        }
        return Assessment(kept: filtered.kept, dropped: filtered.dropped, confidence: confidence,
                          mode: reason == nil ? .auto : .hold, reason: reason)
    }

    /// The owner changed an earlier decision on this topic (overridden, or answered after it ran).
    static func changedBefore(topic: String, in records: [Record], except id: String? = nil) -> Bool {
        records.contains { $0.id != id && $0.topic == topic && ($0.state == .overridden || $0.lateText != nil) }
    }

    /// Hold reasons about the card itself (not about the channel or the feature being off).
    static func isContentHold(_ reason: String?) -> Bool {
        guard let reason else { return false }
        return reason.hasPrefix("category:") || reason.hasPrefix("not_auto:")
            || ["low_confidence", "no_logic_cite", "low_relevance", "changed_before", "similar_to_held"].contains(reason)
    }

    /// When a record's `similarWindow` starts: when it was answered, ran or expired; else when it was posted.
    static func windowStart(_ r: Record) -> Date {
        max(r.resolvedAt ?? r.createdAt, r.lateAt ?? r.createdAt)
    }

    /// A card held for its content, held by the owner (바꿔), or changed by the owner, within `similarWindow` of
    /// its resolution (or posting, while unresolved).
    static func heldBefore(_ r: Record, now: Date) -> Bool {
        guard now.timeIntervalSince(windowStart(r)) < similarWindow else { return false }
        if r.state == .overridden || r.lateText != nil { return true }
        if r.state == .held && r.holdReason == nil { return true }
        return isContentHold(r.holdReason)
    }

    /// A card still open, or one that ran (by timer or owner OK) less than `similarWindow` ago, counted from when
    /// it ran: a repeat of it must not run a second time on its own.
    static func openOrRanBefore(_ r: Record, now: Date) -> Bool {
        if r.state.isOpen { return true }
        guard now.timeIntervalSince(windowStart(r)) < similarWindow else { return false }
        return r.state == .autoExecuted || r.state == .confirmed
    }

    /// The request repeats such a card (held, open or already run): the same topic, the same options, or the
    /// question reworded.
    /// `replacing`: the open card this request supersedes (counts only if it was held).
    static func similarToHeld(_ request: Request, topic: String, in records: [Record], except id: String? = nil,
                              replacing: String? = nil, now: Date) -> Bool {
        let options = Set(request.options.map { guardText([$0]) })
        return records.contains { r in
            guard r.id != id,
                  heldBefore(r, now: now) || (r.id != replacing && openOrRanBefore(r, now: now)) else { return false }
            return r.topic == topic || Set(r.choices.map { guardText([$0]) }) == options
                || similarity(r.question, request.question) >= minSimilarity
        }
    }

    /// Jaccard of character bigrams, spaces and punctuation left out.
    static func similarity(_ a: String, _ b: String) -> Double {
        func bigrams(_ text: String) -> Set<String> {
            let chars = Array(dropPunctuation(guardText([text]), with: nil).replacingOccurrences(of: " ", with: ""))
            guard chars.count >= 2 else { return Set(chars.map(String.init)) }
            return Set((0..<(chars.count - 1)).map { String(chars[$0...$0 + 1]) })
        }
        let x = bigrams(a)
        let y = bigrams(b)
        let union = x.union(y).count
        return union == 0 ? 0 : Double(x.intersection(y).count) / Double(union)
    }

    // MARK: Topic and limits

    /// The caller's topic, else a hash of the question (lowercased, spaces collapsed).
    static func topicKey(_ request: Request) -> String {
        if let topic = request.topic { return topic }
        let normalized = request.question.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "q-" + String(hash, radix: 16)
    }

    static func openRecord(topic: String, in records: [Record]) -> Record? {
        records.first { $0.topic == topic && $0.state.isOpen }
    }

    static func rateRefusal(_ records: [Record], replacing: String? = nil, now: Date, settings: Settings) -> String? {
        let open = records.filter { $0.state.isOpen && $0.id != replacing }.count
        if open >= settings.maxPending { return "열린 대리 결정이 \(open)개야 (최대 \(settings.maxPending)). 답이 오거나 만료된 뒤 다시 해" }
        let hour = records.filter { now.timeIntervalSince($0.createdAt) < 3600 }.count
        if hour >= settings.maxPerHour { return "한 시간에 \(settings.maxPerHour)개까지만 올릴 수 있어" }
        let day = records.filter { now.timeIntervalSince($0.createdAt) < 86400 }.count
        if day >= settings.maxPerDay { return "하루에 \(settings.maxPerDay)개까지만 올릴 수 있어" }
        return nil
    }

    static func isQuiet(_ now: Date, settings: Settings, timeZone: TimeZone = .current) -> Bool {
        guard let start = settings.quietStart, let end = settings.quietEnd, start != end else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start < end ? (start..<end).contains(minute) : (minute >= start || minute < end)
    }

    /// The first moment after `date` that is outside quiet hours (`date` itself when it is not quiet);
    /// nil when no quiet hours are set.
    static func quietEnd(after date: Date, settings: Settings, timeZone: TimeZone = .current) -> Date? {
        guard settings.quietStart != nil, settings.quietEnd != nil, settings.quietStart != settings.quietEnd else { return nil }
        guard isQuiet(date, settings: settings, timeZone: timeZone) else { return date }
        let minuteStart = Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 60).rounded(.down) * 60)
        for step in 1...1440 {
            let candidate = minuteStart.addingTimeInterval(TimeInterval(step) * 60)
            if !isQuiet(candidate, settings: settings, timeZone: timeZone) { return candidate }
        }
        return nil
    }

    // MARK: Records and the state machine

    struct Record: Equatable {
        var id: String
        var question: String
        var choices: [String]
        var pick: String
        var reason: String
        /// Kept cites only (verified owner words or prior proxy records).
        var cites: [Int]
        /// Excerpts of the kept cites, as shown on the card and the bot message.
        var excerpts: [Int: String] = [:]
        var context: String?
        var confidence: Confidence
        var mode: Mode
        var holdReason: String?
        var category: String?
        var topic: String
        var createdAt: Date
        /// When the timer runs it (auto mode only). Moved later after a restart or wake.
        var deadline: Date?
        /// The deadline the card was posted with.
        var firstDeadline: Date?
        var quiet: Bool
        var state: State
        var answerText: String? = nil
        var by: String? = nil
        var resolvedAt: Date? = nil
        /// A reply after the timer ran it; "" = a cancel without text (아니 / 바꿔).
        var lateText: String? = nil
        var lateAt: Date? = nil
        var delivered = false
        var lateDelivered = false
        /// owner_decide_status already handed out the result (`reported`) / the answer after the run (`lateReported`).
        var reported = false
        var lateReported = false

        init(id: String, question: String, choices: [String], pick: String, reason: String, cites: [Int],
             excerpts: [Int: String] = [:], context: String?, confidence: Confidence, mode: Mode, holdReason: String?,
             category: String?, topic: String, createdAt: Date, deadline: Date?, quiet: Bool, state: State) {
            self.id = id
            self.question = question
            self.choices = choices
            self.pick = pick
            self.reason = reason
            self.cites = cites
            self.excerpts = excerpts
            self.context = context
            self.confidence = confidence
            self.mode = mode
            self.holdReason = holdReason
            self.category = category
            self.topic = topic
            self.createdAt = createdAt
            self.deadline = deadline
            self.firstDeadline = deadline
            self.quiet = quiet
            self.state = state
        }
    }

    /// The request a record was posted from, for the checks run again before the timer runs it.
    static func request(of r: Record) -> Request {
        Request(question: r.question, options: r.choices, pick: r.pick, reason: r.reason, cites: r.cites,
                category: r.category, topic: r.topic, context: r.context, timeoutMinutes: nil, replace: false)
    }

    enum Input: Equatable {
        case ok
        case change
        case text(String)
        case timer
        case expire
        case supersede
    }

    enum Step: Equatable {
        case resolve(State, text: String?)
        /// 바꿔 without text: the timer stops, the card waits for the text.
        case hold
        /// A reply after the timer already ran it ("" = cancel without text).
        case late(String)
        case ignore
    }

    static func step(_ record: Record, _ input: Input, now: Date) -> Step {
        switch record.state {
        case .pending, .held:
            switch input {
            case .ok: return .resolve(.confirmed, text: nil)
            case .change: return record.state == .pending ? .hold : .ignore
            case .text(let text): return .resolve(.overridden, text: text)
            case .timer:
                guard record.state == .pending, record.mode == .auto, let deadline = record.deadline, now >= deadline else { return .ignore }
                return .resolve(.autoExecuted, text: nil)
            case .expire:
                let waits = record.state == .held || record.mode == .hold
                if waits { return now.timeIntervalSince(record.createdAt) >= holdExpiry ? .resolve(.expired, text: nil) : .ignore }
                // The latest deadline the owner was told (moved by a restart, wake or the end of quiet hours).
                guard let last = record.deadline ?? record.firstDeadline else { return .ignore }
                return now.timeIntervalSince(last) >= staleAutoExpiry ? .resolve(.expired, text: nil) : .ignore
            case .supersede: return .resolve(.superseded, text: nil)
            }
        case .autoExecuted:
            guard record.lateText == nil else { return .ignore }
            switch input {
            case .text(let text): return .late(text)
            case .change: return .late("")
            default: return .ignore
            }
        case .confirmed, .overridden, .expired, .superseded:
            return .ignore
        }
    }

    /// A reply from the owner: OK, 바꿔 / 아니 (or nothing usable), or the text to follow.
    static func input(reply: String) -> Input {
        let text = clean(reply, keepNewlines: true)
        let key = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!~ "))
        if ["ok", "okay", "오케이", "ㅇㅋ", "확인", "좋아", "yes", "응", "ㅇㅇ", "그래"].contains(key) { return .ok }
        if key.isEmpty || ["바꿔", "바꿔줘", "change", "no", "아니", "아니야", "취소", "cancel", "stop", "하지마", "하지 마"].contains(key) {
            return .change
        }
        return .text(String(text.prefix(maxReplyText)))
    }

    // MARK: Decisions file lines (each signed by the center)

    static let okOption = (id: "ok", label: "OK")
    static let changeOption = (id: "change", label: "바꿔")

    /// The card (MOBILE-PROTOCOL.md §10.10 shape, `kind: proxy`): the phone shows it with OK / 바꿔.
    static func cardLine(_ r: Record) -> [String: Any] {
        var out: [String: Any] = [
            "id": r.id, "kind": "proxy", "from": "controller", "title": cardTitle(r),
            "options": [["id": okOption.id, "label": okOption.label], ["id": changeOption.id, "label": changeOption.label]],
            "recommend": okOption.id, "createdAt": timestamp(r.createdAt),
            "question": r.question, "choices": r.choices, "pick": r.pick, "reason": r.reason, "cites": r.cites,
            "citeExcerpts": r.cites.compactMap { id in r.excerpts[id].map { ["id": id, "excerpt": $0] as [String: Any] } },
            "confidence": r.confidence.rawValue, "mode": r.mode.rawValue, "topic": r.topic, "quiet": r.quiet,
        ]
        out["deadline"] = r.firstDeadline.map { timestamp($0) as Any } ?? NSNull()
        if let reason = r.holdReason { out["holdReason"] = reason }
        if let category = r.category { out["category"] = category }
        if let context = r.context { out["context"] = context }
        return out
    }

    /// The phone card title (cut at 500 by the phone list): the pick and the reason first, so nothing in the
    /// question can push them out or fake them; then the question on one line and the cite excerpts.
    static func cardTitle(_ r: Record) -> String {
        let tail = r.mode == .auto ? (r.quiet ? quietWaitText : "답 없으면 \(minutes(r))분 뒤 실행") : "답이 올 때까지 기다림"
        var lines = ["대신 정함: \(oneLine(r.pick, max: maxOption))", "이유: \(oneLine(r.reason, max: maxReason))",
                     "질문: \(oneLine(r.question, max: maxQuestionShown))"]
        lines += r.cites.compactMap { id in r.excerpts[id].map { "근거 #\(id): \($0)" } }
        let body = String(lines.joined(separator: "\n").prefix(500 - tail.count - 1))
        return body + "\n" + tail
    }

    /// The one resolution line (`answer` + `option` like any card answer, so the phone shows it answered).
    static func resolutionLine(id: String, state: State, text: String?, by: String, now: Date) -> [String: Any] {
        let option: String
        switch state {
        case .confirmed: option = okOption.id
        case .overridden: option = changeOption.id
        case .autoExecuted: option = "auto"
        case .expired: option = "expired"
        case .superseded: option = "superseded"
        case .pending, .held: option = "none"
        }
        var out: [String: Any] = ["answer": id, "option": option, "outcome": state.rawValue, "by": by, "ts": timestamp(now)]
        if let text { out["note"] = text }
        return out
    }

    static func heldLine(id: String, by: String, reason: String?, now: Date) -> [String: Any] {
        var out: [String: Any] = ["proxyHeld": id, "by": by, "ts": timestamp(now)]
        if let reason { out["reason"] = reason }
        return out
    }

    static func lateLine(id: String, text: String, by: String, now: Date) -> [String: Any] {
        ["proxyLate": id, "note": text, "by": by, "ts": timestamp(now)]
    }

    static func deliveredLine(id: String, late: Bool, now: Date) -> [String: Any] {
        ["proxyDelivered": id, "late": late, "ts": timestamp(now)]
    }

    /// owner_decide_status handed out this result once: later calls say already_reported.
    static func reportedLine(id: String, late: Bool, action: String, now: Date) -> [String: Any] {
        ["proxyReported": id, "late": late, "action": action, "ts": timestamp(now)]
    }

    /// Proxy records from the decisions file. Only lines signed with `key` count (anything else, including other
    /// cards and answers written by other programs, is skipped). The first resolution line wins.
    static func records(from data: Data, key: SymmetricKey) -> [Record] {
        var records: [Record] = []
        var index: [String: Int] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], isSigned(o, key: key) else { continue }
            if o["kind"] as? String == "proxy", let id = o["id"] as? String, index[id] == nil,
               let record = record(card: o) {
                index[id] = records.count
                records.append(record)
            } else if let id = o["answer"] as? String, let i = index[id], records[i].state.isOpen,
                      let outcome = (o["outcome"] as? String).flatMap(State.init(rawValue:)), !outcome.isOpen {
                records[i].state = outcome
                records[i].answerText = o["note"] as? String
                records[i].by = o["by"] as? String
                records[i].resolvedAt = (o["ts"] as? String).flatMap(date)
            } else if let id = o["proxyHeld"] as? String, let i = index[id], records[i].state == .pending {
                records[i].state = .held
                if let reason = o["reason"] as? String { records[i].holdReason = reason }
            } else if let id = o["proxyLate"] as? String, let i = index[id], records[i].state == .autoExecuted,
                      records[i].lateText == nil {
                records[i].lateText = o["note"] as? String ?? ""
                records[i].lateAt = (o["ts"] as? String).flatMap(date)
            } else if let id = o["proxyDelivered"] as? String, let i = index[id] {
                if o["late"] as? Bool == true { records[i].lateDelivered = true } else { records[i].delivered = true }
            } else if let id = o["proxyReported"] as? String, let i = index[id], !records[i].state.isOpen {
                if o["late"] as? Bool == true { records[i].lateReported = true } else { records[i].reported = true }
            }
        }
        return records
    }

    private static func record(card o: [String: Any]) -> Record? {
        guard let id = o["id"] as? String, FloatMobileDecisions.isValidID(id), let question = o["question"] as? String,
              let choices = o["choices"] as? [String], let pick = o["pick"] as? String, let reason = o["reason"] as? String,
              let created = (o["createdAt"] as? String).flatMap(date),
              let mode = (o["mode"] as? String).flatMap(Mode.init(rawValue:)),
              let confidence = (o["confidence"] as? String).flatMap(Confidence.init(rawValue:)) else { return nil }
        let deadline = (o["deadline"] as? String).flatMap(date)
        var excerpts: [Int: String] = [:]
        for item in o["citeExcerpts"] as? [[String: Any]] ?? [] {
            if let id = (item["id"] as? NSNumber)?.intValue, let text = item["excerpt"] as? String { excerpts[id] = text }
        }
        // An auto card without a readable deadline never runs on the timer.
        return Record(id: id, question: question, choices: choices, pick: pick, reason: reason,
                      cites: (o["cites"] as? [NSNumber] ?? []).map(\.intValue), excerpts: excerpts,
                      context: o["context"] as? String, confidence: confidence, mode: deadline == nil ? .hold : mode,
                      holdReason: o["holdReason"] as? String, category: o["category"] as? String,
                      topic: o["topic"] as? String ?? "", createdAt: created, deadline: deadline,
                      quiet: o["quiet"] as? Bool ?? false, state: .pending)
    }

    // MARK: Texts

    /// The owner bot message: the pick and the reason first, then the question, the cite excerpts and when it runs.
    static func botText(_ r: Record, minutesLeft: Int) -> String {
        var text = "대신 정함: \(oneLine(r.pick, max: maxOption))\n이유: \(oneLine(r.reason, max: maxReason))"
        text += "\n질문: \(oneLine(r.question, max: maxQuestionShown))"
        let cites = r.cites.map { id in r.excerpts[id].map { "#\(id) 「\($0)」" } ?? "#\(id)" }
        text += "\n근거:" + (cites.isEmpty ? " 없음" : "\n" + cites.joined(separator: "\n"))
        let willAutoRun = r.mode == .auto && r.state == .pending
        if willAutoRun && r.quiet {
            text += "\n" + quietWaitText
        } else if willAutoRun {
            text += "\n\(minutesLeft)분 뒤 실행 · 답장하면 그걸 따름"
        } else {
            text += "\n답이 올 때까지 실행 안 함 (\(holdText(r.holdReason)))"
        }
        if let context = r.context { text += "\n참고: " + oneLine(context, max: 300) }
        text += r.state == .held ? "\n이 메시지에 답장: OK · 또는 바꿀 내용" : "\n이 메시지에 답장: OK · 바꿔 · 또는 바꿀 내용"
        return String(text.prefix(3500))
    }

    static func followUpText(_ r: Record) -> String {
        "뭘로 바꿀지 이 메시지에 답장해줘 (결정 \(r.id): \(oneLine(r.pick, max: maxOption)))"
    }

    static func holdText(_ reason: String?) -> String {
        guard let reason else { return "확인 필요" }
        if reason == "category:uncategorized" { return "종류(category)가 없음" }
        if reason == "category:mixed_script" { return "다른 문자를 섞어 쓴 단어가 있음" }
        if reason == "category:spelled_jamo" { return "자모를 풀어 쓴 낱말이 있음" }
        if reason == "category:not_safe_kind" { return "자동 실행은 일정·문구·순서·이름·디자인 종류만 · 이 종류는 늘 오너 답을 기다림" }
        if reason == "category:action_verb" { return "행동 동사가 카드 종류의 안전 범위에 안 맞음" }
        if reason == "category:off_kind" { return "카드 종류에 안 맞는 낱말이 있거나 종류 낱말이 없음" }
        if reason.hasPrefix("category:") { return "자동 실행 안 하는 종류: " + String(reason.dropFirst("category:".count)) }
        if reason.hasPrefix("not_auto:") {
            return "오너가 자동 실행을 허락한 종류가 아님: " + String(reason.dropFirst("not_auto:".count))
        }
        switch reason {
        case "disabled": return "대리 결정이 꺼져 있음"
        case "low_confidence": return "근거가 약함"
        case "no_logic_cite": return "오너가 직접 밝힌 결정 이유(오너결정논리) 근거가 없음"
        case "low_relevance": return "근거가 이 질문과 잘 안 맞음"
        case "changed_before": return "이 주제는 오너가 전에 바꾼 적 있음"
        case "similar_to_held": return "최근 보류되거나 오너가 바꾼 결정과 비슷함"
        case "no_channel": return "알릴 채널이 없음"
        case "channel_lost": return "봇 질문이 끊김"
        default: return reason
        }
    }

    /// The line typed into the controller pane once the result is in: only the id and that a result arrived.
    /// The pick and the owner's answer come from owner_decide_status, never from typed text.
    static func paneLine(_ r: Record) -> String? {
        switch r.state {
        case .confirmed, .autoExecuted, .overridden, .expired: return "[\(lineHeader) \(r.id)] 결과 도착 — owner_decide_status로 확인"
        case .pending, .held, .superseded: return nil
        }
    }

    static func lateLine(_ r: Record) -> String? {
        guard r.state == .autoExecuted, r.lateText != nil else { return nil }
        return "[\(lineHeader) \(r.id)] 실행 뒤 오너 답 도착 — owner_decide_status로 확인"
    }

    /// What the controller should do now (owner_decide_status `action`). A run or an owner answer is handed out
    /// once; after that (also after a restart) it is already_reported.
    static func action(_ r: Record) -> String {
        let fresh = freshAction(r)
        guard isReportable(fresh) else { return fresh }
        return (r.lateText != nil ? r.lateReported : r.reported) ? "already_reported" : fresh
    }

    /// The action without the once-only rule.
    static func freshAction(_ r: Record) -> String {
        switch r.state {
        case .pending, .held: return "wait"
        case .confirmed: return "run_pick"
        case .autoExecuted:
            guard let late = r.lateText else { return "run_pick" }
            return late.isEmpty ? "owner_cancelled_after_run" : "owner_answered_after_run"
        case .overridden: return "follow_owner_answer"
        case .expired, .superseded: return "do_not_run"
        }
    }

    /// Actions that make the controller do something (handed out once).
    static func isReportable(_ action: String) -> Bool {
        ["run_pick", "follow_owner_answer", "owner_cancelled_after_run", "owner_answered_after_run"].contains(action)
    }

    // MARK: Memory

    static func memoryOutcome(_ state: State) -> String? {
        switch state {
        case .confirmed: "확인"
        case .autoExecuted: "자동"
        case .overridden: "변경"
        case .expired: "만료"
        case .pending, .held, .superseded: nil
        }
    }

    /// stdin for `mem decide-record` (kept cites only).
    static func memoryPayload(_ r: Record, outcome: String) -> String? {
        var text = "Q: \(r.question)\npick: \(r.pick)\nreason: \(r.reason)\noutcome: \(outcome)"
        if let answer = r.answerText, r.state == .overridden { text += "\nowner: " + answer }
        if let late = r.lateText { text += "\nowner (after it ran): " + (late.isEmpty ? "취소 (내용 없음)" : late) }
        let object: [String: Any] = ["id": r.id, "outcome": outcome, "text": String(text.prefix(2000)), "cites": r.cites]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Helpers

    /// The wait the card was posted with, in minutes.
    static func minutes(_ r: Record) -> Int {
        guard let deadline = r.firstDeadline ?? r.deadline else { return 0 }
        return max(1, Int((deadline.timeIntervalSince(r.createdAt) / 60).rounded()))
    }

    static func timestamp(_ date: Date) -> String { FloatMobileProtocol.timestamp(date) }

    static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

/// The proxy-decision integrity key: 32 random bytes in a self-only login Keychain item (like the connected-apps
/// key), created on first use. Signs every proxy line in the decisions file and the settings file. Nil when the
/// Keychain refuses (or in the unit-test host): nothing is posted and nothing runs.
enum FloatProxyDecisionKey {
    static var service: String { (Bundle.main.bundleIdentifier ?? "do.float.term") + ".owner-decide" }

    static let shared: SymmetricKey? = FloatTerm.isUnitTestHost ? nil : loadOrCreate()

    static func store() -> FloatSecretStore {
        FloatKeychainSecretStore(service: service, account: "hmac", label: "Floaterm proxy decision integrity key")
    }

    static func loadOrCreate(store: FloatSecretStore = store()) -> SymmetricKey? {
        switch store.trustedRead() {
        case .found(let data):
            return data.count == 32 ? SymmetricKey(data: data) : nil
        case .missing:
            let bytes = FloatAPIAppStore.secureRandom(32)
            return store.replace(with: bytes) == .added ? SymmetricKey(data: bytes) : nil
        case .failed:
            return nil
        }
    }
}
