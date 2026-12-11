ALTER TABLE messages
  MODIFY COLUMN content MEDIUMTEXT NOT NULL,
  ADD KEY idx_msg_delivered (delivered_at, created_at);
