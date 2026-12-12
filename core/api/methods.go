package api

import (
	"reflect"
	"time"
)

// Mode says how a call may be made.
type Mode string

const (
	// Sync calls only read the database (or flip a flag) and may be made on
	// the UI thread. They are also available as ordinary async calls.
	Sync Mode = "sync"
	// Async calls go through the app's worker and answer in milliseconds.
	Async Mode = "async"
	// Op calls can take long. They answer {"pending": id} at once; the
	// result arrives as an OpDone event with that id.
	Op Mode = "op"
)

// None is the params or result of a call that has none.
type None struct{}

// Method is one call across the boundary.
type Method struct {
	Name   string
	Mode   Mode
	Doc    string
	Params reflect.Type
	Result reflect.Type
}

func def[P, R any](name string, mode Mode, doc string) Method {
	return Method{Name: name, Mode: mode, Doc: doc, Params: reflect.TypeFor[P](), Result: reflect.TypeFor[R]()}
}

// ---- params and small results ----

type OpenParams struct {
	// SessionKey is the 32-byte key for the saved sign-in, base64, on
	// platforms where the app holds it (Android Keystore). Empty elsewhere.
	SessionKey string `json:"sessionKey"`
	// What this copy of the app is, for the updater: its version (0.3.0), its
	// build number (it grows with every release; 0 for a development build)
	// and its UI variant.
	AppVersion string `json:"appVersion"`
	AppBuild   int    `json:"appBuild"`
	Variant    string `json:"variant"`
	// UpdateURL, in test builds, is where to look for updates in place of
	// the project's releases (a local folder served over HTTP). A release
	// found there must still be signed with the release key.
	UpdateURL string `json:"updateUrl"`
}

type ChatListParams struct {
	Folder Folder `json:"folder"`
}

type ConvParams struct {
	ConvID string `json:"convId"`
}

type ChatResult struct {
	Chat *Chat `json:"chat"` // nil: no such chat
}

type ThreadWindowParams struct {
	ConvID string `json:"convId"`
	// Around, if set, centres the window on that message (opening a search
	// hit); otherwise the window is the newest messages.
	Around string `json:"around"`
	// Before, if set, asks for messages older than that message (scrolling up).
	Before string `json:"before"`
	// After, if set, asks for messages newer than that message (scrolling
	// down in a window that doesn't reach the newest message).
	After string `json:"after"`
	Limit int    `json:"limit"` // default 100, at most 200
}

type ThreadChangesParams struct {
	ConvID   string `json:"convId"`
	SinceRev int64  `json:"sinceRev"`
	// OldestID is the oldest message the caller has loaded; changes to older
	// ones are left out.
	OldestID string `json:"oldestId"`
	// NewestID is set when the caller's window doesn't reach the chat's
	// newest message: changes to newer ones are left out too.
	NewestID string `json:"newestId"`
}

type SearchParams struct {
	Query  string `json:"query"`
	ConvID string `json:"convId"` // set: search only this chat
	Limit  int    `json:"limit"`  // default 200
}

type SharedItemsParams struct {
	ConvID string `json:"convId"`
	Kind   string `json:"kind"` // "media", "files" or "links"
	Limit  int    `json:"limit"`
	Offset int    `json:"offset"`
}

type ContactsParams struct {
	Query string `json:"query"` // empty: the suggestions shown before typing
	Limit int    `json:"limit"`
}

type ContactsResult struct {
	Contacts []Contact `json:"contacts"`
}

type PresenceParams struct {
	// Foreground: the window is focused (desktop) or the app is on screen (phone).
	Foreground bool `json:"foreground"`
	// VisibleConvID is the chat on screen, if any. Messages arriving in it
	// while Foreground are marked read.
	VisibleConvID string `json:"visibleConvId"`
}

type ConditionsParams struct {
	// HistoryAllowed: the device is in a state where downloading history is
	// fine (on Android: Wi-Fi and charging). Reason says why not.
	HistoryAllowed bool   `json:"historyAllowed"`
	Reason         string `json:"reason"`
}

type SetDraftParams struct {
	ConvID    string `json:"convId"`
	Text      string `json:"text"`
	ReplyToID string `json:"replyToId"`
}

type DraftFilesParams struct {
	ConvID string   `json:"convId"`
	Paths  []string `json:"paths"`
}

type DraftBytesParams struct {
	ConvID string `json:"convId"`
	Name   string `json:"name"`
	Mime   string `json:"mime"`
	Base64 string `json:"base64"`
}

type PathResult struct {
	Path string `json:"path"` // empty: not available
}

type SendDraftParams struct {
	ConvID string `json:"convId"`
	// SendAt schedules the draft instead of sending it now.
	SendAt *time.Time `json:"sendAt"`
}

type SendTextParams struct {
	ConvID string `json:"convId"`
	Text   string `json:"text"`
}

type MessageParams struct {
	MessageID string `json:"messageId"`
}

type ReactParams struct {
	MessageID string `json:"messageId"`
	Emoji     string `json:"emoji"`
}

type FlagParams struct {
	ConvID string `json:"convId"`
	On     bool   `json:"on"`
}

type BlockParams struct {
	ConvID  string `json:"convId"`
	Blocked bool   `json:"blocked"`
	Report  bool   `json:"report"`
}

type MovePinParams struct {
	ConvID  string `json:"convId"`
	ToIndex int    `json:"toIndex"`
}

type RenameParams struct {
	ConvID string `json:"convId"`
	Name   string `json:"name"`
}

type StartChatParams struct {
	Numbers   []string `json:"numbers"`
	GroupName string   `json:"groupName"`
}

type ForwardParams struct {
	MessageID string `json:"messageId"`
	ToConvID  string `json:"toConvId"`
}

type MediaParams struct {
	MessageID string `json:"messageId"`
	Index     int    `json:"index"`
	Thumbnail bool   `json:"thumbnail"` // the preview picture instead of the file
	// Retry (requestFullMedia): ask again though it was asked for already.
	Retry bool `json:"retry"`
}

type AvatarParams struct {
	PhotoKey string `json:"photoKey"`
}

type TypingParams struct {
	ConvID string `json:"convId"`
	Typing bool   `json:"typing"`
}

type PairParams struct {
	// Cookies is the Google sign-in: a JSON object of cookie name to value, a
	// browser extension's export, or a Cookie header.
	Cookies string `json:"cookies"`
}

type WakeParams struct {
	// Fresh: the process was started for this wake-up, so the connection is new.
	Fresh bool `json:"fresh"`
}

type WakeResult struct {
	// CaughtUp: the engine fetched what arrived. False means it could not
	// (offline, signed out) and the system's own notification should stay.
	CaughtUp bool `json:"caughtUp"`
	// EffectSeq is the last Effect produced by this wake-up. Once the app has
	// handled effects up to it, every notification for it is on screen.
	EffectSeq int64 `json:"effectSeq"`
}

type NotificationReplyParams struct {
	ConvID string `json:"convId"`
	Text   string `json:"text"`
}

type AckParams struct {
	Seq int64 `json:"seq"`
}

// Methods is every call across the boundary. The order is the order of the
// generated Dart file.
var Methods = []Method{
	// -- life cycle --
	def[None, BuildInfo]("selfCheck", Async, "Checks the SQLite built into the core and says what the core is made of."),
	def[OpenParams, Status]("open", Op, "Takes the data folder, opens the database (importing the old cache the first time, with progress in Status.import) and starts the engine. Everything else needs this first."),
	def[None, Status]("status", Sync, "The app's state apart from chats. Read it again when the \"status\" scope is dirty."),
	def[PairParams, None]("pair", Op, "Signs in with Google cookies and pairs with the phone. The emoji to confirm arrives as a pair_emoji effect."),
	def[None, None]("unpair", Op, "Removes this device from the Google account and forgets the sign-in. Chats and history stay."),
	def[None, None]("shutdown", Async, "Stops the engine and closes the database, for quitting or replacing the app."),
	def[None, None]("simulateSignOut", Async, "For trying out the signed-out state (debug builds offer it): behaves as if Google had signed this device out, until the next successful connection."),

	// -- what the user is looking at --
	def[PresenceParams, None]("setPresence", Sync, "Tells the engine whether the app is on screen and which chat is showing. Call on every change, in order."),
	def[None, None]("userActivity", Async, "The user touched the app. Only needed while Status.conn is inactive, at most once a second."),
	def[ConditionsParams, None]("setConditions", Async, "Whether the device is in a state to download history."),
	def[WakeParams, WakeResult]("wake", Op, "The system woke the app for new messages: reconnect if needed, fetch what arrived and produce the notifications."),
	def[AckParams, None]("effectsHandled", Async, "The app has acted on every effect up to this number."),

	// -- reading --
	def[ChatListParams, ChatList]("chatList", Sync, "A folder's chats. Read again when \"chats\" is dirty."),
	def[ConvParams, ChatResult]("chat", Sync, "One chat."),
	def[ThreadWindowParams, ThreadWindow]("threadWindow", Sync, "A stretch of a chat: the newest messages, those around one message, or those before one."),
	def[ThreadChangesParams, ThreadChanges]("threadChanges", Sync, "What changed in a chat since a revision. Ask when \"thread:<id>\" is dirty."),
	def[ConvParams, None]("loadOlder", Async, "Fetches older messages of a chat from the phone if they aren't here yet; they arrive as a change to the thread."),
	def[SearchParams, SearchResults]("search", Async, "Searches chat names and message text, in all chats or one."),
	def[SharedItemsParams, SharedItems]("sharedItems", Async, "A chat's photos and videos, files, or links."),
	def[ContactsParams, ContactsResult]("contacts", Async, "People a new message can go to."),
	def[ConvParams, Draft]("draft", Sync, "What is waiting in a chat's composer."),
	def[None, EngineSettings]("settings", Sync, "The preferences the engine acts on."),
	def[None, UIPrefs]("uiPrefs", Sync, "The UI's own preferences."),

	// -- composing and sending --
	def[SetDraftParams, None]("setDraft", Async, "Saves the composer's text and reply target."),
	def[DraftFilesParams, Draft]("addDraftFiles", Async, "Attaches files to a chat's draft. Files that can't be sent are left out and reported as error effects."),
	def[DraftBytesParams, Draft]("addDraftBytes", Async, "Attaches pasted or dropped data to a chat's draft."),
	def[DraftFilesParams, Draft]("removeDraftFiles", Async, "Removes attachments from a chat's draft."),
	def[ConvParams, PathResult]("newVoicePath", Async, "A place to record a voice message for this chat."),
	def[SendDraftParams, None]("sendDraft", Async, "Sends (or schedules) what is in the composer: attachments in order, then the text."),
	def[SendTextParams, None]("sendText", Async, "Sends a text without touching the draft."),
	def[MessageParams, None]("retrySend", Async, "Try Again on a message that wasn't delivered: sends it as a new message."),
	def[MessageParams, None]("discardSend", Async, "Deletes a message that is waiting, scheduled or wasn't delivered."),
	def[MessageParams, None]("sendNow", Async, "Sends a scheduled or held message now."),
	def[MessageParams, Draft]("editScheduled", Async, "Puts a scheduled message back in the composer and cancels it."),
	def[ForwardParams, Draft]("forward", Op, "Copies a message's text and attachments into another chat's draft."),
	def[TypingParams, None]("setTyping", Async, "Shows or hides the typing indicator for the other side."),
	def[NotificationReplyParams, None]("notificationReply", Async, "A reply typed into a notification. Kept until it can be sent."),
	def[ConvParams, None]("notificationMarkRead", Async, "Mark as Read tapped on a notification. Kept until it can be done."),

	// -- acting on messages and chats --
	def[ReactParams, None]("react", Async, "Adds the reaction, or removes it if it is already mine."),
	def[MessageParams, None]("deleteMessage", Async, "Deletes a message for me."),
	def[FlagParams, None]("setRead", Async, "Marks a chat read or unread, here and on the phone."),
	def[FlagParams, None]("setMuted", Async, "Hide Alerts, here and on the phone."),
	def[FlagParams, None]("setPinned", Async, "Pins or unpins a chat on this device."),
	def[MovePinParams, None]("movePin", Async, "Moves a pin to another place."),
	def[FlagParams, None]("setArchived", Async, "Archives or unarchives a chat."),
	def[BlockParams, None]("setBlocked", Async, "Blocks or unblocks a chat, optionally reporting spam."),
	def[ConvParams, None]("deleteChat", Async, "Deletes a chat."),
	def[RenameParams, None]("renameGroup", Async, "Renames an RCS group."),
	def[StartChatParams, ChatResult]("startChat", Op, "Finds or creates the chat with these numbers."),
	def[FlagParams, None]("refreshFolder", Async, "Reads the archive (on=false) or spam folder (on=true) from the phone again."),

	// -- files --
	def[MediaParams, PathResult]("mediaFile", Op, "Downloads an attachment (or its preview) and gives its path. Answers at once when it is already here."),
	def[MediaParams, None]("requestFullMedia", Async, "Asks the phone to upload the full file of an attachment it only sent a preview for."),
	def[AvatarParams, PathResult]("avatarFile", Sync, "The picture for a chat or person if it is here, and makes sure it gets fetched if not."),

	// -- settings --
	def[EngineSettings, None]("setSettings", Async, "Changes the engine's preferences."),
	def[UIPrefs, None]("setUIPrefs", Async, "Stores the UI's preferences."),

	// -- updates --
	def[None, UpdateInfo]("checkForUpdate", Op, "Looks for a newer version now and downloads it."),
	def[None, None]("applyUpdate", Op, "Replaces the app with the downloaded version (Linux, Windows). The app should quit and start again when this succeeds."),
}

// Types lists every struct and enum that crosses the boundary without being
// reachable from Methods (events), for the generator.
var Types = []reflect.Type{
	reflect.TypeFor[Dirty](),
	reflect.TypeFor[Effect](),
	reflect.TypeFor[OpDone](),
}

// Enum is a string type with a fixed set of values.
type Enum struct {
	Type   reflect.Type
	Values []string
}

func enum[T ~string](values ...T) Enum {
	e := Enum{Type: reflect.TypeFor[T]()}
	for _, v := range values {
		e.Values = append(e.Values, string(v))
	}
	return e
}

// Enums is every enum that crosses the boundary, with its values.
var Enums = []Enum{
	enum(ConnDisconnected, ConnConnecting, ConnConnected, ConnPhoneOffline, ConnInactive, ConnError, ConnSignedOut, ConnSessionLocked),
	enum(StatusQueued, StatusScheduled, StatusHeld, StatusSending, StatusSent, StatusDelivered, StatusRead, StatusFailed, StatusReceived, StatusDeleted, StatusTombstone, StatusOther),
	enum(TransportSMS, TransportMMS, TransportRCS, TransportUnknown),
	enum(FolderInbox, FolderArchive, FolderSpam),
	enum(ErrInternal, ErrInvalid, ErrNotFound, ErrNotOpen, ErrNotConnected, ErrSignedOut, ErrInUse, ErrRefused, ErrLimit),
	enum(HistoryIdle, HistoryListing, HistoryCatchingUp, HistoryRecent, HistoryFull, HistoryPaused),
	enum(EffectNotify, EffectDismiss, EffectSignedOut, EffectSignedIn, EffectPairEmoji, EffectError, EffectTiming),
}
