package api

import "time"

// ---- enums (Dart gets an enum with the same values, plus `unknown`) ----

// ConnState is the state of the connection to the phone.
type ConnState string

const (
	ConnDisconnected  ConnState = "disconnected"
	ConnConnecting    ConnState = "connecting"
	ConnConnected     ConnState = "connected"
	ConnPhoneOffline  ConnState = "phone_offline"
	ConnInactive      ConnState = "inactive" // another device holds the phone's attention; recovered silently
	ConnError         ConnState = "error"
	ConnSignedOut     ConnState = "signed_out"
	ConnSessionLocked ConnState = "session_locked" // the saved sign-in can't be read right now (keyring locked)
)

// MessageStatus is where a message is in its life.
type MessageStatus string

const (
	StatusQueued    MessageStatus = "queued"    // waiting here (offline, or behind another message)
	StatusScheduled MessageStatus = "scheduled" // waiting for its send time
	StatusHeld      MessageStatus = "held"      // scheduled, but overdue: waits for Send Now / Discard
	StatusSending   MessageStatus = "sending"
	StatusSent      MessageStatus = "sent"
	StatusDelivered MessageStatus = "delivered"
	StatusRead      MessageStatus = "read"
	StatusFailed    MessageStatus = "failed"
	StatusReceived  MessageStatus = "received"
	StatusDeleted   MessageStatus = "deleted"
	StatusTombstone MessageStatus = "tombstone" // a system line ("X joined", "encryption on")
	StatusOther     MessageStatus = "other"
)

// Transport is how a message travelled.
type Transport string

const (
	TransportSMS     Transport = "sms"
	TransportMMS     Transport = "mms"
	TransportRCS     Transport = "rcs"
	TransportUnknown Transport = "unknown"
)

// Folder is a list of chats.
type Folder string

const (
	FolderInbox   Folder = "inbox"
	FolderArchive Folder = "archive"
	FolderSpam    Folder = "spam"
)

// ErrorCode says why a call failed, for the app to act on. The message beside
// it is already written for the user.
type ErrorCode string

const (
	ErrInternal     ErrorCode = "internal"
	ErrInvalid      ErrorCode = "invalid"       // the request made no sense
	ErrNotFound     ErrorCode = "not_found"     // no such chat or message
	ErrNotOpen      ErrorCode = "not_open"      // the database isn't open yet
	ErrNotConnected ErrorCode = "not_connected" // needs the phone, and it isn't reachable
	ErrSignedOut    ErrorCode = "signed_out"
	ErrInUse        ErrorCode = "in_use"  // another process has this data folder
	ErrRefused      ErrorCode = "refused" // the phone said no, or didn't do it
	ErrLimit        ErrorCode = "limit"   // a limit was hit (9 pins, 100 MB attachment)
)

// HistoryPhase is what the background history download is doing.
type HistoryPhase string

const (
	HistoryIdle       HistoryPhase = "idle"
	HistoryListing    HistoryPhase = "listing"
	HistoryCatchingUp HistoryPhase = "catching_up"
	HistoryRecent     HistoryPhase = "recent"
	HistoryFull       HistoryPhase = "full"
	HistoryPaused     HistoryPhase = "paused"
)

// EffectType names an Effect.
type EffectType string

const (
	EffectNotify    EffectType = "notify"     // show a notification
	EffectDismiss   EffectType = "dismiss"    // take a chat's notification down
	EffectSignedOut EffectType = "signed_out" // tell the user once that Google signed them out
	EffectSignedIn  EffectType = "signed_in"  // take that notice down
	EffectPairEmoji EffectType = "pair_emoji" // the emoji to confirm on the phone
	EffectError     EffectType = "error"      // something the user asked for failed
	EffectTiming    EffectType = "timing"     // a startup timing mark, for the log
)

// ---- data ----

// Participant is one person in a chat.
type Participant struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	FullName string `json:"fullName"`
	Number   string `json:"number"`
	IsMe     bool   `json:"isMe"`
	Color    string `json:"color"`
	Hidden   bool   `json:"hidden"` // not shown as a member (someone who left, a duplicate of me)
}

// Chat is one row of a chat list, with everything the row shows.
type Chat struct {
	ID            string        `json:"id"`
	Name          string        `json:"name"`
	IsGroup       bool          `json:"isGroup"`
	IsRCS         bool          `json:"isRcs"`
	Unread        bool          `json:"unread"`
	Muted         bool          `json:"muted"`
	Pinned        bool          `json:"pinned"`
	Archived      bool          `json:"archived"`
	Blocked       bool          `json:"blocked"`
	ReadOnly      bool          `json:"readOnly"`
	LastMessageAt time.Time     `json:"lastMessageAt"`
	LastMessageID string        `json:"lastMessageId"`
	Preview       string        `json:"preview"`
	PreviewFromMe bool          `json:"previewFromMe"`
	DraftPreview  string        `json:"draftPreview"` // non-empty: the row shows "Draft: …"
	Typing        bool          `json:"typing"`
	AvatarColor   string        `json:"avatarColor"`
	PhotoKey      string        `json:"photoKey"` // what to ask avatarFile for; empty: initials only
	Participants  []Participant `json:"participants"`
}

// ChatList is one folder's chats, ready to draw.
type ChatList struct {
	Folder  Folder `json:"folder"`
	Pinned  []Chat `json:"pinned"`  // inbox only, in the device's pin order
	Chats   []Chat `json:"chats"`   // newest first, pins excluded
	Loading bool   `json:"loading"` // the folder is still being read from the phone
	Rev     int64  `json:"rev"`
}

// Attachment is one picture, video, clip or file in a message.
type Attachment struct {
	Index        int    `json:"index"` // position in the message; with the message id it names the attachment
	Name         string `json:"name"`
	MimeType     string `json:"mimeType"`
	Size         int64  `json:"size"`
	Width        int64  `json:"width"`
	Height       int64  `json:"height"`
	HasFull      bool   `json:"hasFull"`      // the full file can be fetched (else only a thumbnail, or nothing yet)
	HasThumbnail bool   `json:"hasThumbnail"` // the phone sent a preview picture
	LocalPath    string `json:"localPath"`    // a file already on this device (being sent, or downloaded)
}

// Reaction is one emoji on a message and who added it.
type Reaction struct {
	Emoji          string   `json:"emoji"`
	ParticipantIDs []string `json:"participantIds"`
	Mine           bool     `json:"mine"`
}

// Message is one bubble: a message the phone has, or one still waiting here.
type Message struct {
	ID          string        `json:"id"`
	ConvID      string        `json:"convId"`
	Key         string        `json:"key"` // stable across "waiting here" -> "the phone has it"; use as the widget key
	SenderID    string        `json:"senderId"`
	SenderName  string        `json:"senderName"`
	FromMe      bool          `json:"fromMe"`
	At          time.Time     `json:"at"`
	Text        string        `json:"text"`
	Subject     string        `json:"subject"`
	Attachments []Attachment  `json:"attachments"`
	Reactions   []Reaction    `json:"reactions"`
	ReplyToID   string        `json:"replyToId"`
	Status      MessageStatus `json:"status"`
	Transport   Transport     `json:"transport"`
	E2EE        bool          `json:"e2ee"`
	Local       bool          `json:"local"`  // not on the phone (yet): queued, scheduled, sending or failed here
	SendAt      *time.Time    `json:"sendAt"` // scheduled messages
	Error       string        `json:"error"`  // why it failed, for the "Not Delivered" menu
	CanReply    bool          `json:"canReply"`
	Rev         int64         `json:"rev"`
}

// ThreadWindow is a stretch of one chat, newest first.
type ThreadWindow struct {
	ConvID       string    `json:"convId"`
	Messages     []Message `json:"messages"`     // messages the phone has, newest first
	Pending      []Message `json:"pending"`      // waiting or failed here, oldest first (drawn below Messages)
	Scheduled    []Message `json:"scheduled"`    // scheduled for later, soonest first
	ReachedStart bool      `json:"reachedStart"` // nothing older exists
	ReachedEnd   bool      `json:"reachedEnd"`   // the window ends at the chat's newest message
	LoadingOlder bool      `json:"loadingOlder"`
	Rev          int64     `json:"rev"`
}

// ThreadChanges is what changed in a chat since a revision.
type ThreadChanges struct {
	ConvID    string    `json:"convId"`
	Changed   []Message `json:"changed"` // new or updated (a deleted message comes with status deleted)
	Pending   []Message `json:"pending"` // the whole waiting list (it is short)
	Scheduled []Message `json:"scheduled"`
	Rev       int64     `json:"rev"`
}

// Draft is what is waiting in a chat's composer.
type Draft struct {
	ConvID      string   `json:"convId"`
	Text        string   `json:"text"`
	Attachments []string `json:"attachments"` // file paths, in order
	ReplyToID   string   `json:"replyToId"`
}

// SearchHit is one message found by search.
type SearchHit struct {
	Message Message `json:"message"`
	Snippet string  `json:"snippet"` // matches are wrapped in \u0001 … \u0002
}

// SearchResults is what a search found.
type SearchResults struct {
	Chats    []Chat      `json:"chats"`
	Messages []SearchHit `json:"messages"`
}

// Contact is a person a new message can be addressed to.
type Contact struct {
	Name          string `json:"name"`
	Number        string `json:"number"`
	ParticipantID string `json:"participantId"`
	Color         string `json:"color"`
}

// SharedItem is one entry of a chat's Photos & Videos or Files list, or
// (for links) a message whose text may hold a link: the app finds the links
// in it.
type SharedItem struct {
	Message    Message `json:"message"`
	Attachment int     `json:"attachment"` // index into Message.Attachments; -1 for links
}

// SharedItems is one page of such a list.
type SharedItems struct {
	Items    []SharedItem `json:"items"`
	Complete bool         `json:"complete"` // false while this chat's history is still downloading
}

// PhoneSettings are Google Messages' own RCS switches (read-only here).
type PhoneSettings struct {
	SendReadReceipts     bool `json:"sendReadReceipts"`
	ShowTypingIndicators bool `json:"showTypingIndicators"`
}

// EngineSettings are the preferences the engine acts on. (How the app looks
// is the UI's business: see UIPrefs.)
type EngineSettings struct {
	Notifications        bool `json:"notifications"`
	NotificationPreview  bool `json:"notificationPreview"`
	NotificationSound    bool `json:"notificationSound"`
	NotifyWhenFocused    bool `json:"notifyWhenFocused"`
	SendTypingIndicators bool `json:"sendTypingIndicators"`
	DownloadHistory      bool `json:"downloadHistory"`
	CheckForUpdates      bool `json:"checkForUpdates"`
	IncludePrereleases   bool `json:"includePrereleases"`
}

// UIPrefs is the UI's own preferences, stored for it as one JSON document
// the engine never looks inside (so a new look needs no engine change).
type UIPrefs struct {
	JSON string `json:"json"`
}

// HistoryProgress is how far the background history download has got.
type HistoryProgress struct {
	Phase          HistoryPhase `json:"phase"`
	ChatsDone      int          `json:"chatsDone"`
	ChatsTotal     int          `json:"chatsTotal"`
	MessagesStored int64        `json:"messagesStored"`
	WaitingFor     string       `json:"waitingFor"` // why it is paused ("Waiting for Wi-Fi"), if it is
	LastCompleted  *time.Time   `json:"lastCompleted"`
}

// ImportProgress is how far the one-time import of the old cache has got.
type ImportProgress struct {
	Running bool   `json:"running"`
	Done    int64  `json:"done"`
	Total   int64  `json:"total"`
	Error   string `json:"error"` // non-empty: it failed and can be retried; nothing was lost
}

// UpdateInfo is what the updater knows.
type UpdateInfo struct {
	Current     string `json:"current"`
	Variant     string `json:"variant"`
	Available   string `json:"available"`   // a newer version, if one was found
	Downloaded  bool   `json:"downloaded"`  // it is verified and ready: offer "Restart to update"
	FilePath    string `json:"filePath"`    // the verified file (Android hands it to the installer)
	Unsupported string `json:"unsupported"` // why this copy can't update itself (run from the build folder)
}

// Status is everything about the app's state that isn't a chat.
type Status struct {
	Conn           ConnState       `json:"conn"`
	HasSession     bool            `json:"hasSession"`
	SignedOut      bool            `json:"signedOut"`
	SessionStorage string          `json:"sessionStorage"` // "keyring", "file" or ""
	DataDir        string          `json:"dataDir"`
	Open           bool            `json:"open"` // the database is open and calls can be made
	Import         ImportProgress  `json:"import"`
	History        HistoryProgress `json:"history"`
	Phone          *PhoneSettings  `json:"phone"`       // nil until the phone has reported them
	Held           []Message       `json:"held"`        // scheduled messages that came due while kMessage wasn't running
	UnreadChats    int             `json:"unreadChats"` // unread and not muted, for the tray dot
	Update         UpdateInfo      `json:"update"`
	Rev            int64           `json:"rev"`
}

// BuildInfo is what this build of the core is made of.
type BuildInfo struct {
	SQLite string `json:"sqlite"`
	Go     string `json:"go"`
	OS     string `json:"os"`
	Arch   string `json:"arch"`
}

// ---- events ----

// Dirty says that things changed and should be read again. Scopes are
// "chats", "status", "settings", "contacts", "progress" (the history
// download moved on: it is in Status), "thread:<chat id>", "draft:<chat id>",
// "media:<message id>" and "avatar:<photo key>".
// Several changes are merged into one Dirty, so there is never a backlog.
type Dirty struct {
	Scopes []string `json:"scopes"`
	Rev    int64    `json:"rev"`
}

// Notice is a message to announce as a notification.
type Notice struct {
	ConvID    string    `json:"convId"`
	MessageID string    `json:"messageId"`
	ChatName  string    `json:"chatName"`
	Sender    string    `json:"sender"`
	IsGroup   bool      `json:"isGroup"`
	Body      string    `json:"body"`
	At        time.Time `json:"at"`
	Sound     bool      `json:"sound"`
}

// Effect is something the app must do, exactly once and in order. Which
// fields are set depends on Type.
type Effect struct {
	Seq    int64      `json:"seq"`
	Type   EffectType `json:"type"`
	Notify *Notice    `json:"notify"` // notify
	ConvID string     `json:"convId"` // dismiss
	Text   string     `json:"text"`   // pair_emoji: the emoji; error: the message; timing: the mark
}

// OpDone is the result of a call that answered "pending".
type OpDone struct {
	ID     int64     `json:"id"`
	OK     bool      `json:"ok"`
	Code   ErrorCode `json:"code"`
	Error  string    `json:"error"`
	Result RawJSON   `json:"result"`
}

// RawJSON is a JSON value passed through as is.
type RawJSON []byte

// MarshalJSON implements json.Marshaler.
func (r RawJSON) MarshalJSON() ([]byte, error) {
	if len(r) == 0 {
		return []byte("null"), nil
	}
	return r, nil
}

// UnmarshalJSON implements json.Unmarshaler.
func (r *RawJSON) UnmarshalJSON(b []byte) error {
	*r = append((*r)[:0], b...)
	return nil
}
