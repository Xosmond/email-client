-- Unread count of each account's INBOX (STATUS UNSEEN), refreshed on every check. The relay
-- sums it into the app icon's badge for every device. NULL until the first check reports it.
ALTER TABLE accounts ADD COLUMN unseen INTEGER;
