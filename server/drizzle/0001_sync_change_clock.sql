ALTER TABLE `folders` ADD `changed_at` integer DEFAULT 0 NOT NULL;--> statement-breakpoint
UPDATE `folders` SET `changed_at` = CAST(strftime('%s', 'now') AS INTEGER) * 1000;--> statement-breakpoint
CREATE INDEX `folders_user_changed_idx` ON `folders` (`user_id`,`changed_at`);--> statement-breakpoint
ALTER TABLE `notes` ADD `changed_at` integer DEFAULT 0 NOT NULL;--> statement-breakpoint
UPDATE `notes` SET `changed_at` = CAST(strftime('%s', 'now') AS INTEGER) * 1000;--> statement-breakpoint
CREATE INDEX `notes_user_changed_idx` ON `notes` (`user_id`,`changed_at`);
