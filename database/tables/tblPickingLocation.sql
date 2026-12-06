/****** Object:  Table [dbo].[tblPickingLocation]    Script Date: 2026. 11. 17. ******/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE TABLE [dbo].[tblPickingLocation](
	[id] [int] IDENTITY(1,1) NOT NULL,
	[SiteCode] [varchar](10) NOT NULL,
	[StationID] [varchar](50) NOT NULL,
	[LocationGLABsID] [varchar](50) NOT NULL,
	[LocationType] [varchar](50) NULL,
	[LocationName] [nvarchar](200) NOT NULL,
	[LocationSeq] [int] NOT NULL,
	[PackingType] [varchar](50) NULL,
	[CargoOperationGLABsID] [varchar](50) NULL,
	[PartnerGLABsID] [varchar](50) NULL,
	[CreateDate] [datetime] NOT NULL,
PRIMARY KEY CLUSTERED 
(
	[id] ASC
)WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, OPTIMIZE_FOR_SEQUENTIAL_KEY = OFF) ON [PRIMARY]
) ON [PRIMARY]
GO

CREATE NONCLUSTERED INDEX [IX_tblPickingLocation_StationID] ON [dbo].[tblPickingLocation]
(
	[StationID] ASC,
	[LocationGLABsID] ASC
)
INCLUDE([LocationName], [LocationSeq]) ON [PRIMARY]
GO

ALTER TABLE [dbo].[tblPickingLocation] ADD DEFAULT (getdate()) FOR [CreateDate]
GO
