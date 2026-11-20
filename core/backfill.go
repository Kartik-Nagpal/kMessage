package kcore

import (
	"context"
	"time"
)

type BackfillOptions struct {
	PageSize int           // messages per request (default 50)
	Delay    time.Duration // pause between pages to avoid hammering the phone (default 500ms)
	Start    *Cursor       // resume point (nil = start from newest)
}

// Backfill pages backwards through a conversation until the start of history,
// calling onPage after each page with the cursor to resume from. Returning an
// error from onPage stops the backfill. The caller persists the cursor so an
// interrupted backfill resumes where it left off.
func (c *Core) Backfill(ctx context.Context, convID string, opts BackfillOptions, onPage func(page *MessagePage) error) error {
	if opts.PageSize <= 0 {
		opts.PageSize = 50
	}
	if opts.Delay <= 0 {
		opts.Delay = 500 * time.Millisecond
	}
	cursor := opts.Start
	for {
		page, err := c.FetchMessages(ctx, convID, opts.PageSize, cursor)
		if err != nil {
			return err
		}
		if err := onPage(page); err != nil {
			return err
		}
		if page.Next == nil {
			return nil
		}
		cursor = page.Next
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(opts.Delay):
		}
	}
}
