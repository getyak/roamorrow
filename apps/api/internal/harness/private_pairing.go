package harness

import (
	"context"
	"crypto/subtle"
	"database/sql"
	"errors"
	"golang.org/x/crypto/bcrypt"
	"strings"
	"time"
	"unicode/utf8"
)

// The private owner is created locally, never by the network login endpoint.
const privateOwner = "owner@private.invalid"

func ProvisionPrivateOwner(ctx context.Context, db *sql.DB, password, ticket string) error {
	if !validAccountSecret(ticket) || utf8.RuneCountInString(strings.TrimSpace(password)) < 6 || len(password) > 72 {
		return errAccountRejected
	}
	tx, err := db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err = tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(12593758)"); err != nil {
		return err
	}
	var id, hash string
	err = tx.QueryRowContext(ctx, "SELECT id::text,password_hash FROM harness.accounts WHERE email=$1 AND disabled_at IS NULL FOR UPDATE", privateOwner).Scan(&id, &hash)
	if errors.Is(err, sql.ErrNoRows) {
		h, e := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
		if e != nil {
			return e
		}
		err = tx.QueryRowContext(ctx, `INSERT INTO harness.accounts(id,email,email_verified_at,password_hash)
   SELECT gen_random_uuid(),$1,now(),$2 WHERE NOT EXISTS(SELECT 1 FROM harness.accounts) RETURNING id::text`, privateOwner, string(h)).Scan(&id)
	} else if err == nil && bcrypt.CompareHashAndPassword([]byte(hash), []byte(password)) != nil {
		return errAccountRejected
	}
	if err != nil {
		return err
	}
	if _, err = tx.ExecContext(ctx, `INSERT INTO harness.private_invitations(account_id,digest,expires_at)
 VALUES ($1,$2,now()+interval '5 minutes') ON CONFLICT(account_id) DO UPDATE SET digest=EXCLUDED.digest,expires_at=EXCLUDED.expires_at`, id, accountDigest(ticket)); err != nil {
		return err
	}
	return tx.Commit()
}

func (a *firstPartyAuth) redeem(ctx context.Context, ticket string, now time.Time) (accountTokens, error) {
	if !validAccountSecret(ticket) {
		return accountTokens{}, errAccountRejected
	}
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return accountTokens{}, err
	}
	defer tx.Rollback()
	var u accountAuthUser
	var digest []byte
	err = tx.QueryRowContext(ctx, `DELETE FROM harness.private_invitations i USING harness.accounts a
 WHERE i.account_id=a.id AND a.disabled_at IS NULL AND a.email=$1 AND i.digest=$2 AND i.expires_at>$3
 RETURNING a.id::text,a.email,a.email_verified_at,i.digest`, privateOwner, accountDigest(ticket), now).Scan(&u.ID, &u.Email, &u.EmailVerifiedAt, &digest)
	if errors.Is(err, sql.ErrNoRows) {
		return accountTokens{}, errAccountRejected
	}
	if err != nil {
		return accountTokens{}, err
	}
	if subtle.ConstantTimeCompare(digest, accountDigest(ticket)) != 1 {
		return accountTokens{}, errAccountRejected
	}
	return finishIdentitySession(ctx, tx, u, now)
}
