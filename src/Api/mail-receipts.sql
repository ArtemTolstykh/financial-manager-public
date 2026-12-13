CREATE TABLE IF NOT EXISTS receipts.mailboxes (
    space_id uuid NOT NULL REFERENCES identity.spaces(id),
    mailbox_key text NOT NULL,
    uid_validity bigint NOT NULL,
    last_uid bigint NOT NULL DEFAULT 0,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (space_id, mailbox_key)
);

CREATE TABLE IF NOT EXISTS receipts.mail_messages (
    space_id uuid NOT NULL,
    mailbox_key text NOT NULL,
    uid_validity bigint NOT NULL,
    uid bigint NOT NULL,
    draft_id uuid REFERENCES receipts.drafts(id),
    status text NOT NULL,
    parser_version integer NOT NULL,
    PRIMARY KEY (space_id, mailbox_key, uid_validity, uid),
    FOREIGN KEY (space_id, mailbox_key) REFERENCES receipts.mailboxes(space_id, mailbox_key)
);
CREATE INDEX IF NOT EXISTS receipt_mail_draft ON receipts.mail_messages(space_id, draft_id) WHERE draft_id IS NOT NULL;
