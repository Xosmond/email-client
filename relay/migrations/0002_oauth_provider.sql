-- Sign-in with Google (XOAUTH2 for Gmail) next to Microsoft. The tenant only
-- applies to Microsoft; existing XOAUTH2 accounts are all Outlook.
ALTER TABLE accounts ADD COLUMN oauth_provider text
    CHECK (oauth_provider IN ('microsoft', 'google'));

UPDATE accounts SET oauth_provider = 'microsoft' WHERE auth_kind = 'xoauth2';

ALTER TABLE accounts DROP CONSTRAINT accounts_check;

ALTER TABLE accounts ADD CONSTRAINT accounts_oauth_check CHECK (
    auth_kind <> 'xoauth2'
    OR (oauth_client_id IS NOT NULL
        AND (oauth_provider = 'google'
             OR (oauth_provider = 'microsoft' AND oauth_tenant IS NOT NULL)))
);
