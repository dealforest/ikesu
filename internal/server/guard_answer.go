package server

import (
	"slices"

	"github.com/kazuph/ikesu/internal/api"
)

// guardAnswerHuman は、command_guard の判断待ちを「承認」する回答が、人の窓口から来たか（BUG-2）。
//
// 人の窓口として認めるのは次のどれか。
//   - 登録済みのブリッジ（Mac の判断待ちパネル・Slack・Android）。サーバー自身が公式の
//     プラグインから起動したプロセスの子孫であることを、開始時刻つきで確かめる（guardBridgeMatches）。
//   - 配布している署名の Ikesu.app が、自分でつないで送った回答で、ペイン・job と無関係なもの
//     （desktopConn）。window は、この窓か、表示中の画面からの回答であること。
//   - 表示中の画面（ikesu の TUI）からの回答で、相手がペイン・job と無関係なもの。
//   - CLI（ikesu decision answer）で、相手がペイン・job と無関係で、制御端末を持つもの。端末を持た
//     ない CLI（job・daemon・ssh のコマンド実行・離れたプロセス）は、ペインから仕込めるため認めない。
//
// 承認でない回答（却下・取り消し・文字だけ）は権限を減らすだけなので、ペイン・job と無関係で
// あればよい（端末は要らない）。
//
// 限界: 同じユーザーで任意のプログラム（setsid と新しい pty を自分で用意するもの、画面の通信を
// 自分で話すもの）を走らせれば、ここは見分けられない。guard はそのような専用のプログラムを
// 書いて走らせることまでは止めない（それができれば、絶対パスの exec でシムも通らない）。ここで
// 閉じるのは、シェルの書き方だけで作れる経路（`( cmd & )`・ikesu run・ssh のコマンド実行）。
func (s *Server) guardAnswerHuman(peer int, window bool, approval bool) *api.Error {
	return s.guardAnswerHumanPeer(peer, "", window, approval)
}

func (s *Server) guardAnswerHumanPeer(peer int, peerStart string, window bool, approval bool) *api.Error {
	if s.guardBridgeMatchesPeer(peer, peerStart) {
		return nil
	}
	prov, err := s.guardProvenance(peer)
	if err == nil && peerStart != "" && prov.chain[0].start != peerStart {
		err = errNotPeer
	}
	if err != nil {
		return &api.Error{Code: "permission_denied", Message: "command guard decisions require an authenticated client outside all panes: " + err.Error()}
	}
	if prov.pane != 0 || prov.inJob {
		return &api.Error{Code: "permission_denied", Message: "command guard decisions require an authenticated client outside all panes"}
	}
	if approval && !window && !prov.hasTTY {
		return &api.Error{Code: "permission_denied", Message: "approving a command guard decision requires the ikesu screen, Ikesu.app, a registered bridge, or a terminal outside all panes"}
	}
	return nil
}

// guardAnswerApproves は、回答の選択肢に承認の役割のものがあるか。
func guardAnswerApproves(d api.Decision, p api.DecisionAnswerParams) bool {
	ids := slices.Clone(p.OptionIDs)
	if p.OptionID != nil {
		ids = append(ids, *p.OptionID)
	}
	for _, id := range ids {
		if id == "approve" || id == "day_allow" || api.GuardSpaceDuration(id) > 0 {
			return true
		}
		for _, o := range d.Options {
			if o.ID == id && o.Role != "reject" && o.Role != "cancel" {
				return true
			}
		}
	}
	return false
}
