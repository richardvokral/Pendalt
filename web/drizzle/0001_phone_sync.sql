CREATE TABLE "audio_objects" (
	"key" text PRIMARY KEY NOT NULL,
	"user_id" uuid NOT NULL,
	"content_type" text NOT NULL,
	"base64" text NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE TABLE "chunks" (
	"id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
	"user_id" uuid NOT NULL,
	"device_id" uuid,
	"start_ms" bigint NOT NULL,
	"end_ms" bigint NOT NULL,
	"day" text NOT NULL,
	"frames" integer NOT NULL,
	"audio_ms" integer NOT NULL,
	"bytes" integer NOT NULL,
	"sha256" text NOT NULL,
	"audio_store" text NOT NULL,
	"audio_key" text NOT NULL,
	"status" text DEFAULT 'pending' NOT NULL,
	"attempts" integer DEFAULT 0 NOT NULL,
	"error" text,
	"transcript_id" uuid,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"updated_at" timestamp with time zone DEFAULT now() NOT NULL
);
--> statement-breakpoint
CREATE TABLE "conversations" (
	"id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
	"user_id" uuid NOT NULL,
	"day" text NOT NULL,
	"start_ms" bigint NOT NULL,
	"end_ms" bigint NOT NULL,
	"chunk_ids" jsonb NOT NULL,
	"content_hash" text NOT NULL,
	"transcribed" boolean DEFAULT false NOT NULL,
	"title" text,
	"summary" text,
	"provider" text,
	"model" text,
	"summarized_hash" text,
	"empty" boolean DEFAULT false NOT NULL,
	"attempts" integer DEFAULT 0 NOT NULL,
	"error" text,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	"updated_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "conversations_user_hash" UNIQUE("user_id","content_hash")
);
--> statement-breakpoint
CREATE TABLE "days" (
	"user_id" uuid NOT NULL,
	"day" text NOT NULL,
	"dirty" boolean DEFAULT true NOT NULL,
	"version" integer DEFAULT 0 NOT NULL,
	"start_ms" bigint,
	"end_ms" bigint,
	"audio_ms" integer DEFAULT 0 NOT NULL,
	"chunk_count" integer DEFAULT 0 NOT NULL,
	"conversation_count" integer DEFAULT 0 NOT NULL,
	"content_hash" text,
	"title" text,
	"summary" text,
	"provider" text,
	"model" text,
	"summarized_hash" text,
	"summarize_now" boolean DEFAULT false NOT NULL,
	"attempts" integer DEFAULT 0 NOT NULL,
	"error" text,
	"updated_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "days_pk" PRIMARY KEY("user_id","day")
);
--> statement-breakpoint
CREATE TABLE "leases" (
	"user_id" uuid NOT NULL,
	"name" text NOT NULL,
	"until" timestamp with time zone NOT NULL,
	CONSTRAINT "leases_pk" PRIMARY KEY("user_id","name")
);
--> statement-breakpoint
ALTER TABLE "audio_objects" ADD CONSTRAINT "audio_objects_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "chunks" ADD CONSTRAINT "chunks_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "chunks" ADD CONSTRAINT "chunks_device_id_device_tokens_id_fk" FOREIGN KEY ("device_id") REFERENCES "public"."device_tokens"("id") ON DELETE set null ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "chunks" ADD CONSTRAINT "chunks_transcript_id_transcripts_id_fk" FOREIGN KEY ("transcript_id") REFERENCES "public"."transcripts"("id") ON DELETE set null ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "conversations" ADD CONSTRAINT "conversations_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "days" ADD CONSTRAINT "days_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "leases" ADD CONSTRAINT "leases_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "chunks_user_start" ON "chunks" USING btree ("user_id","start_ms");--> statement-breakpoint
CREATE INDEX "chunks_user_day" ON "chunks" USING btree ("user_id","day");--> statement-breakpoint
CREATE INDEX "chunks_user_status" ON "chunks" USING btree ("user_id","status");--> statement-breakpoint
CREATE INDEX "conversations_user_day" ON "conversations" USING btree ("user_id","day");